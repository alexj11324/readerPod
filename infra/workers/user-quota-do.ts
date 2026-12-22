/**
 * Strongly consistent, per-user Cloudflare Durable Object (`UserQuotaLedgerDO`)
 * unified multi-model micro-USD anti-abuse quota ledger & server-authoritative 7-day trial tracker.
 *
 * Key invariants:
 * - One SQLite-backed Durable Object per user (`idFromName("user:<id>")` or `"anon:<ipHash>"`)
 *   for single-threaded atomic reserve/reconcile with zero race conditions and <2ms edge latency.
 * - Multi-model pricing uses integer micro-USD (`1 USD = 1_000_000 microusd`) sourced directly
 *   from `EDGE_SKU_REGISTRY` so adding or re-pricing any TTS/LLM/STT model automatically weighs
 *   every user's budget accurately without changing tier rules.
 * - Zero-cost paths (`edge_tts:neural` standard TTS for entitled tiers and R2 cache hits) ALWAYS bill `0 microUsd`
 *   and never consume micro-USD budget.
 * - Tier gating & structured error responses:
 *     - `free` ($0, unsubscribed / expired trial): blocks Standard AI voices (`402 TIER_REQUIRED`, `required_tier: "plus"`)
 *       and Frontier AI voices (`402 TIER_REQUIRED`, `required_tier: "pro"`), caps bilingual translation at 15 unique articles/mo,
 *       Folio AI at 30 queries/mo, MCP (OAuth) at 5 requests/day, plus anti-abuse micro-USD safety caps
 *       (`$0.25/mo` -> `402 QUOTA_EXCEEDED`, `$0.10/day` -> `429 RATE_LIMITED`).
 *     - `trial` (server-authoritative 7-day silent trial started on first authenticated call; never resets):
 *       unlocks unlimited Standard AI voices, bounded Frontier AI voices (`2h/mo` = `7,200s`), 150 translated articles/mo,
 *       100 Folio queries/mo, unlimited MCP (OAuth), and `$1.50` (`402 QUOTA_EXCEEDED`) / `$0.60/day` (`429 RATE_LIMITED`) safety budget.
 *     - `plus` ($9.99/mo · $83.99/yr): unlocks unlimited Standard AI voices (`0 microUsd`), blocks Frontier AI voices
 *       (`402 TIER_REQUIRED`, `required_tier: "pro"`, `fallback_to_standard: true`), 150 translated articles/mo,
 *       200 Folio queries/mo, unlimited MCP (OAuth), and `$2.50/mo` (`$0.50/day`) AI safety budget.
 *     - `pro` ($19.99/mo · $143.99/yr): unlocks unlimited Standard AI voices (`0 microUsd`), 5h/mo (`18,000s`) Frontier AI voices
 *       (auto-fallback to unlimited Standard voices on exhaustion), 500 translated articles/mo, 600 Folio queries/mo,
 *       unlimited MCP (OAuth), and `$6.00/mo` (`$1.50/day`) unified AI/audio safety budget.
 * - Two-phase reserve -> reconcile: upstream failures refund 100% of reserved budget immediately,
 *   and abandoned reservations older than 5 minutes auto-expire cleanly.
 *
 * The configured billing authority supplies the paid tier: the existing V1 credential before
 * cutover, or ReaderPod's project-scoped read-only V2 credential when explicitly enabled.
 * Neither credential belongs in version control. After cutover an unavailable V2 verdict
 * never falls back to V1 or the legacy cache, or starts a new trial.
 */

import { DurableObject } from "cloudflare:workers";
import { EDGE_SKU_REGISTRY, MICROUSD_PER_USD } from "./cost-budget-guard";
import {
  revenueCatPurchaseEnvironment, revenueCatV2Enabled, verifiedRevenueCatMembership,
  type PurchaseEnvironment, type RevenueCatMembershipEnv,
} from "./revenuecat-membership";

export type QuotaSubscriptionTier = "free" | "trial" | "plus" | "pro";
export type PaidSubscriptionTier = "free" | "plus" | "pro";
export type QuotaCapability =
  | "tts_standard"
  | "tts_frontier"
  | "translation"
  | "folio"
  | "stt"
  | "mcp";

export interface QuotaLedgerEnv extends RevenueCatMembershipEnv {
  USER_QUOTA_LEDGER?: DurableObjectNamespace<UserQuotaLedgerDO>;
  QUOTA_TRIAL_MONTHLY_MICROUSD?: string;
  QUOTA_TRIAL_DAILY_MICROUSD?: string;
  QUOTA_PLUS_MONTHLY_MICROUSD?: string;
  QUOTA_PLUS_DAILY_MICROUSD?: string;
  QUOTA_PRO_MONTHLY_MICROUSD?: string;
  QUOTA_PRO_DAILY_MICROUSD?: string;
  QUOTA_FREE_MONTHLY_MICROUSD?: string;
  QUOTA_FREE_DAILY_MICROUSD?: string;
  QUOTA_FREE_TRANSLATION_MONTHLY_LIMIT?: string;
  QUOTA_TRIAL_TRANSLATION_MONTHLY_LIMIT?: string;
  QUOTA_PLUS_TRANSLATION_MONTHLY_LIMIT?: string;
  QUOTA_PRO_TRANSLATION_MONTHLY_LIMIT?: string;
  QUOTA_FREE_FOLIO_MONTHLY_LIMIT?: string;
  QUOTA_TRIAL_FOLIO_MONTHLY_LIMIT?: string;
  QUOTA_PLUS_FOLIO_MONTHLY_LIMIT?: string;
  QUOTA_PRO_FOLIO_MONTHLY_LIMIT?: string;
  QUOTA_FREE_MCP_DAILY_LIMIT?: string;
  QUOTA_TRIAL_MCP_DAILY_LIMIT?: string;
  QUOTA_PLUS_MCP_DAILY_LIMIT?: string;
  QUOTA_PRO_MCP_DAILY_LIMIT?: string;
  QUOTA_TRIAL_FRONTIER_TTS_MONTHLY_SECONDS?: string;
  QUOTA_PRO_FRONTIER_TTS_MONTHLY_SECONDS?: string;
  /**
   * REQUIRED Cloudflare Worker Secret (provision via `wrangler secret put REVENUECAT_SECRET_API_KEY`).
   * Never commit to `wrangler.jsonc`. When absent, paid-tier verification fails closed to `"free"`
   * and responses carry `X-ReaderPod-Quota-Degraded: missing_rc_secret`.
   */
  REVENUECAT_SECRET_API_KEY?: string;
  WORKER_SHARED_SECRET?: string;
  INTERNAL_WORKER_SECRET?: string;
  PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS?: string;
}

export const FEED_REFRESH_COOLDOWN_ACQUIRE_PATH = "/feed-refresh-cooldown/acquire" as const;
export const FEED_REFRESH_COOLDOWN_RELEASE_PATH = "/feed-refresh-cooldown/release" as const;
export const DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS = 900 as const; // 15 minutes
export const MIN_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS = 60 as const;
export const MAX_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS = 86_400 as const;

export interface SourceRefreshCooldownAcquireRequest {
  readonly feed_source_id: string;
  readonly user_id: string;
  readonly cooldown_seconds?: number;
  readonly now_ms?: number;
}

export interface SourceRefreshCooldownReleaseRequest {
  readonly feed_source_id: string;
  readonly user_id: string;
  readonly last_triggered_at_ms: number;
}

export type SourceRefreshCooldownAcquireResult =
  | {
      readonly allowed: true;
      readonly next_allowed_at: string;
      readonly triggered_at_ms: number;
    }
  | {
      readonly allowed: false;
      readonly retry_after_seconds: number;
      readonly next_allowed_at: string;
    };

export function resolveProManualFeedRefreshCooldownSeconds(
  env?: Pick<QuotaLedgerEnv, "PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS">
): number {
  const raw = (env?.PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS || "").trim();
  if (!raw) return DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS;
  const parsed = Number.parseInt(raw, 10);
  if (!Number.isInteger(parsed) || parsed <= 0) {
    return DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS;
  }
  return Math.min(
    MAX_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS,
    Math.max(MIN_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS, parsed)
  );
}

export function buildFeedRefreshGateKey(feedSourceId: string): string {
  return `feed-refresh-gate:${feedSourceId.trim()}`;
}

export function resolveFeedRefreshGateStub(
  env: QuotaLedgerEnv,
  feedSourceId: string
): DurableObjectStub | null {
  const normalized = feedSourceId.trim();
  if (!env.USER_QUOTA_LEDGER || !normalized) return null;
  const id = env.USER_QUOTA_LEDGER.idFromName(buildFeedRefreshGateKey(normalized));
  return env.USER_QUOTA_LEDGER.get(id);
}

export const REQUIRED_QUOTA_CLOUDFLARE_SECRETS = ["REVENUECAT_SECRET_API_KEY"] as const;
export const QUOTA_DEGRADED_HEADER = "X-ReaderPod-Quota-Degraded" as const;
export const QUOTA_DEGRADED_MISSING_RC_SECRET = "missing_rc_secret" as const;
export type QuotaDegradedReason = typeof QUOTA_DEGRADED_MISSING_RC_SECRET;

export function getQuotaDegradedReason(env?: QuotaLedgerEnv): QuotaDegradedReason | null {
  const secret = revenueCatV2Enabled(env) ? env?.REVENUECAT_DJANGO_READ_ONLY_API_KEY : env?.REVENUECAT_SECRET_API_KEY;
  return secret?.trim()
    ? null
    : QUOTA_DEGRADED_MISSING_RC_SECRET;
}

export interface TierQuotaPolicy {
  readonly tier: QuotaSubscriptionTier;
  readonly allowStandardTts: boolean;
  readonly allowFrontierTts: boolean;
  readonly dailyMicroUsd: number;
  readonly monthlyMicroUsd: number;
  /** Monthly distinct translated article cap (`null` = unlimited). */
  readonly monthlyTranslationArticleLimit: number | null;
  /** Monthly Folio AI query cap (`null` = unlimited). */
  readonly monthlyFolioQueryLimit: number | null;
  /** Daily MCP (OAuth) invocation cap (`null` = unlimited). */
  readonly dailyMcpLimit: number | null;
  /** Monthly Frontier AI voice duration cap in seconds (`null` = unlimited, `0` = unavailable). */
  readonly monthlyFrontierTtsSecondsLimit: number | null;
}

export interface QuotaReservationRequest {
  readonly skuId: string;
  readonly capability: QuotaCapability;
  readonly estimatedUnits: number;
  readonly estimatedOutputUnits?: number;
  readonly cacheHit?: boolean;
  readonly paidTier: PaidSubscriptionTier | null;
  readonly isAuthenticated: boolean;
  /** Stable per-article identity for distinct monthly translation metering (never double-counts paragraphs/re-opens). */
  readonly articleKey?: string | null;
  /** Optional explicit Frontier TTS duration estimate in milliseconds (defaults to UTF-8 byte estimate). */
  readonly estimatedAudioDurationMs?: number;
  /** When true (e.g. empty blocks membership probe), verifies membership/tier without consuming capability counts. */
  readonly skipCapabilityQuota?: boolean;
  readonly policyOverrides?: Partial<Record<QuotaSubscriptionTier, Partial<TierQuotaPolicy>>>;
  readonly nowMs?: number;
}

export type QuotaBlockedErrorCode =
  | "TIER_REQUIRED"
  | "QUOTA_EXCEEDED"
  | "RATE_LIMITED"
  | "UNKNOWN_SKU"
  | "MEMBERSHIP_UNAVAILABLE";

export interface QuotaBlockedErrorBody {
  readonly code: QuotaBlockedErrorCode;
  readonly message: string;
  readonly required_tier: PaidSubscriptionTier | null;
  readonly current_tier: QuotaSubscriptionTier;
  readonly tier: QuotaSubscriptionTier;
  readonly retry_after_seconds: number | null;
  readonly reset_at: string | null;
  readonly reason?: string;
  readonly used?: number;
  readonly limit?: number;
  readonly fallback_to_standard?: boolean;
}

export interface QuotaReservationResult {
  readonly allowed: boolean;
  readonly status: number;
  readonly code: "OK" | "ZERO_COST_BYPASS" | QuotaBlockedErrorCode;
  readonly reason?: string;
  readonly message?: string;
  readonly reservationId?: string;
  readonly effectiveTier: QuotaSubscriptionTier;
  readonly requiredTier?: PaidSubscriptionTier | null;
  readonly estimatedMicroUsd: number;
  readonly dailyUsedMicroUsd: number;
  readonly dailyCapMicroUsd: number;
  readonly monthlyUsedMicroUsd: number;
  readonly monthlyCapMicroUsd: number;
  readonly retryAfterSeconds?: number;
  readonly resetAtIso?: string | null;
  readonly trialExpiresAtMs?: number | null;
  readonly used?: number;
  readonly limit?: number | null;
  readonly fallbackToStandard?: boolean;
}

export interface QuotaReconcileRequest {
  readonly reservationId: string;
  readonly succeeded: boolean;
  readonly actualMicroUsd?: number;
  readonly actualUnits?: number;
  readonly actualAudioDurationMs?: number;
  readonly nowMs?: number;
}

export interface QuotaStatusResponse {
  readonly effectiveTier: QuotaSubscriptionTier;
  readonly paidTier: PaidSubscriptionTier | null;
  readonly trialActive: boolean;
  readonly trialStartedAtMs: number | null;
  readonly trialExpiresAtMs: number | null;
  readonly trialDaysRemaining: number;
  readonly allowStandardTts: boolean;
  readonly frontierTtsAllowed: boolean;
  readonly dailyUsedMicroUsd: number;
  readonly dailyCapMicroUsd: number;
  readonly monthlyUsedMicroUsd: number;
  readonly monthlyCapMicroUsd: number;
  readonly translationUsedMonth: number;
  readonly translationLimitMonth: number | null;
  readonly folioUsedMonth: number;
  readonly folioLimitMonth: number | null;
  readonly mcpUsedDay: number;
  readonly mcpLimitDay: number | null;
  readonly frontierTtsSecondsUsedMonth: number;
  readonly frontierTtsSecondsLimitMonth: number | null;
  readonly period: string;
  readonly resetAtIso: string;
}

export const PRO_FRONTIER_TTS_MONTHLY_SECONDS = 18_000 as const; // 5 hours / month (300 min)
export const PRO_FRONTIER_TTS_MONTHLY_MS = 18_000_000 as const;
export const TRIAL_FRONTIER_TTS_MONTHLY_SECONDS = 7_200 as const; // 2 hours bounded 7-day trial cap
export const FRONTIER_TTS_ESTIMATED_UTF8_BYTES_PER_SECOND = 15 as const; // 54,000 UTF-8 bytes/hr

export function estimateFrontierTtsDurationMs(utf8Bytes: number): number {
  const safeBytes = Math.max(0, Math.ceil(utf8Bytes));
  if (safeBytes === 0) return 0;
  return Math.max(
    1_000,
    Math.ceil((safeBytes * 1_000) / FRONTIER_TTS_ESTIMATED_UTF8_BYTES_PER_SECOND)
  );
}

/**
 * Conservative shadow rate ($15.00 / 1M UTF-8 bytes) applied to unpriced frontier TTS models
 * (e.g. `xiaomi_mimo:mimo-v2.6-tts`) so they can never be exploited as an unmetered loophole.
 */
export const CONSERVATIVE_FRONTIER_TTS_SHADOW_RATE_MICROUSD_PER_1M = 15_000_000 as const;

export const DEFAULT_TRIAL_DAYS = 7 as const;
export const STALE_RESERVATION_TTL_MS = 5 * 60 * 1000; // 5 minutes
export const TIER_CACHE_TTL_MS = 5 * 60 * 1000; // 5 minutes
export const NON_PRO_TIER_CACHE_TTL_MS = 120_000; // 120 seconds DO SQLite cache for V2 free/plus verdicts
export const SHORT_NON_PRO_TIER_CACHE_TTL_MS = 15_000; // 15 seconds for repeated /v1/quota/me polls
const SHORT_NON_PRO_TIER_CACHE_MAX_ENTRIES = 2_048;

interface ShortNonProCacheEntry {
  readonly tier: "free" | "plus";
  readonly expiresAtMs: number;
}

const shortNonProTierCache = new Map<string, ShortNonProCacheEntry>();

function shortNonProCacheKey(
  mode: "v2" | "v1",
  environment: PurchaseEnvironment,
  userId: string
): string {
  return `${mode}:${environment}:${userId}`;
}

/**
 * Immediately busts the short 15s isolate cache for `free`/`plus` tier polls.
 * Called on purchase/entitlement verification, webhook receipt, and capability enforcement
 * so newly upgraded accounts are recognized on the very next request.
 */
export function invalidateShortPaidTierCache(
  userId?: string,
  environment?: PurchaseEnvironment
): void {
  if (!userId) {
    shortNonProTierCache.clear();
    return;
  }
  const envs: readonly PurchaseEnvironment[] = environment
    ? [environment]
    : ["production", "sandbox"];
  for (const envName of envs) {
    shortNonProTierCache.delete(shortNonProCacheKey("v2", envName, userId));
    shortNonProTierCache.delete(shortNonProCacheKey("v1", envName, userId));
  }
}

function readShortNonProTierCache(
  mode: "v2" | "v1",
  environment: PurchaseEnvironment,
  userId: string,
  nowMs: number
): "free" | "plus" | null {
  const key = shortNonProCacheKey(mode, environment, userId);
  const entry = shortNonProTierCache.get(key);
  if (!entry) return null;
  if (entry.expiresAtMs <= nowMs || entry.expiresAtMs - nowMs > SHORT_NON_PRO_TIER_CACHE_TTL_MS) {
    shortNonProTierCache.delete(key);
    return null;
  }
  return entry.tier;
}

function writeShortNonProTierCache(
  mode: "v2" | "v1",
  environment: PurchaseEnvironment,
  userId: string,
  tier: "free" | "plus",
  nowMs: number
): void {
  const key = shortNonProCacheKey(mode, environment, userId);
  if (
    shortNonProTierCache.size >= SHORT_NON_PRO_TIER_CACHE_MAX_ENTRIES &&
    !shortNonProTierCache.has(key)
  ) {
    const oldestKey = shortNonProTierCache.keys().next().value;
    if (oldestKey !== undefined) {
      shortNonProTierCache.delete(oldestKey);
    }
  }
  shortNonProTierCache.set(key, {
    tier,
    expiresAtMs: nowMs + SHORT_NON_PRO_TIER_CACHE_TTL_MS,
  });
}

// A current Worker can call an older Durable Object during rollout. Only send an
// unverified membership to paths that an older ledger rejects without acting on it.
export const EXISTING_TRIAL_STATUS_PATH = "/status/existing-trial";
const EXISTING_TRIAL_RESERVE_PATH = "/reserve/existing-trial";

export const DEFAULT_TIER_QUOTA_POLICIES: Readonly<Record<QuotaSubscriptionTier, TierQuotaPolicy>> = {
  free: {
    tier: "free",
    allowStandardTts: false, // AI voices require ReaderPod Plus or Pro
    allowFrontierTts: false,
    dailyMicroUsd: 100_000, // $0.10 / day safety cap
    monthlyMicroUsd: 250_000, // $0.25 / month safety cap
    monthlyTranslationArticleLimit: 15, // 15 unique translated articles / month
    monthlyFolioQueryLimit: 30, // 30 Folio AI queries / month
    dailyMcpLimit: 5, // 5 MCP (OAuth) requests / day
    monthlyFrontierTtsSecondsLimit: 0,
  },
  trial: {
    tier: "trial",
    allowStandardTts: true, // Unlimited Standard AI voices during 7-day trial
    allowFrontierTts: true,
    dailyMicroUsd: 600_000, // $0.60 / day
    monthlyMicroUsd: 1_500_000, // $1.50 across 7-day trial
    monthlyTranslationArticleLimit: 150, // 150 unique translated articles / month
    monthlyFolioQueryLimit: 100, // 100 Folio AI queries / month
    dailyMcpLimit: null, // Unlimited MCP (OAuth)
    monthlyFrontierTtsSecondsLimit: TRIAL_FRONTIER_TTS_MONTHLY_SECONDS, // 2h bounded trial cap
  },
  plus: {
    tier: "plus",
    allowStandardTts: true, // Unlimited Standard AI voices (Edge Neural, 0 microUsd)
    allowFrontierTts: false,
    dailyMicroUsd: 500_000, // $0.50 / day for translation + Folio
    monthlyMicroUsd: 2_500_000, // $2.50 / month
    monthlyTranslationArticleLimit: 150, // 150 unique translated articles / month
    monthlyFolioQueryLimit: 200, // 200 Folio AI queries / month
    dailyMcpLimit: null, // Unlimited MCP (OAuth)
    monthlyFrontierTtsSecondsLimit: 0,
  },
  pro: {
    tier: "pro",
    allowStandardTts: true, // Unlimited Standard AI voices (Edge Neural, 0 microUsd)
    allowFrontierTts: true, // 5h/mo Fish Audio / MiMo + auto-fallback to unlimited Standard voices
    dailyMicroUsd: 1_500_000, // $1.50 / day
    monthlyMicroUsd: 6_000_000, // $6.00 / month unified frontier pool
    monthlyTranslationArticleLimit: 500, // 500 unique translated articles / month
    monthlyFolioQueryLimit: 600, // 600 Folio AI queries / month
    dailyMcpLimit: null, // Unlimited MCP (OAuth)
    monthlyFrontierTtsSecondsLimit: PRO_FRONTIER_TTS_MONTHLY_SECONDS, // 5h/mo (18,000 sec)
  },
};

function parsePositiveIntEnv(raw: string | undefined, fallback: number): number {
  const trimmed = (raw || "").trim();
  if (!trimmed) return fallback;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

function parseOptionalPositiveIntEnv(raw: string | undefined, fallback: number | null): number | null {
  const trimmed = (raw || "").trim();
  if (!trimmed) return fallback;
  const lower = trimmed.toLowerCase();
  if (lower === "null" || lower === "unlimited") return null;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

export function resolveQuotaPoliciesFromEnv(
  env?: QuotaLedgerEnv
): Record<QuotaSubscriptionTier, TierQuotaPolicy> {
  return {
    free: {
      ...DEFAULT_TIER_QUOTA_POLICIES.free,
      dailyMicroUsd: parsePositiveIntEnv(env?.QUOTA_FREE_DAILY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.free.dailyMicroUsd),
      monthlyMicroUsd: parsePositiveIntEnv(env?.QUOTA_FREE_MONTHLY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.free.monthlyMicroUsd),
      monthlyTranslationArticleLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_FREE_TRANSLATION_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.free.monthlyTranslationArticleLimit
      ),
      monthlyFolioQueryLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_FREE_FOLIO_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.free.monthlyFolioQueryLimit
      ),
      dailyMcpLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_FREE_MCP_DAILY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.free.dailyMcpLimit
      ),
    },
    trial: {
      ...DEFAULT_TIER_QUOTA_POLICIES.trial,
      dailyMicroUsd: parsePositiveIntEnv(env?.QUOTA_TRIAL_DAILY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.trial.dailyMicroUsd),
      monthlyMicroUsd: parsePositiveIntEnv(env?.QUOTA_TRIAL_MONTHLY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyMicroUsd),
      monthlyTranslationArticleLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_TRIAL_TRANSLATION_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyTranslationArticleLimit
      ),
      monthlyFolioQueryLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_TRIAL_FOLIO_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyFolioQueryLimit
      ),
      dailyMcpLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_TRIAL_MCP_DAILY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.trial.dailyMcpLimit
      ),
      monthlyFrontierTtsSecondsLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_TRIAL_FRONTIER_TTS_MONTHLY_SECONDS,
        DEFAULT_TIER_QUOTA_POLICIES.trial.monthlyFrontierTtsSecondsLimit
      ),
    },
    plus: {
      ...DEFAULT_TIER_QUOTA_POLICIES.plus,
      dailyMicroUsd: parsePositiveIntEnv(env?.QUOTA_PLUS_DAILY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.plus.dailyMicroUsd),
      monthlyMicroUsd: parsePositiveIntEnv(env?.QUOTA_PLUS_MONTHLY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyMicroUsd),
      monthlyTranslationArticleLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PLUS_TRANSLATION_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyTranslationArticleLimit
      ),
      monthlyFolioQueryLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PLUS_FOLIO_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.plus.monthlyFolioQueryLimit
      ),
      dailyMcpLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PLUS_MCP_DAILY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.plus.dailyMcpLimit
      ),
    },
    pro: {
      ...DEFAULT_TIER_QUOTA_POLICIES.pro,
      dailyMicroUsd: parsePositiveIntEnv(env?.QUOTA_PRO_DAILY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.pro.dailyMicroUsd),
      monthlyMicroUsd: parsePositiveIntEnv(env?.QUOTA_PRO_MONTHLY_MICROUSD, DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyMicroUsd),
      monthlyTranslationArticleLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PRO_TRANSLATION_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyTranslationArticleLimit
      ),
      monthlyFolioQueryLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PRO_FOLIO_MONTHLY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyFolioQueryLimit
      ),
      dailyMcpLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PRO_MCP_DAILY_LIMIT,
        DEFAULT_TIER_QUOTA_POLICIES.pro.dailyMcpLimit
      ),
      monthlyFrontierTtsSecondsLimit: parseOptionalPositiveIntEnv(
        env?.QUOTA_PRO_FRONTIER_TTS_MONTHLY_SECONDS,
        DEFAULT_TIER_QUOTA_POLICIES.pro.monthlyFrontierTtsSecondsLimit
      ),
    },
  };
}

/**
 * Computes UTF-8 byte length (matches Fish Audio's UTF-8 byte billing accurately for English & CJK).
 */
export function utf8ByteLength(text: string): number {
  return new TextEncoder().encode(text).byteLength;
}

/**
 * Unified multi-model integer micro-USD cost estimator backed by `EDGE_SKU_REGISTRY`.
 *
 * - Always bills `0` for `edge_tts:neural` and cache hits.
 * - Uses `max(unitPrice, postPromoUnitPrice)` for time-limited promos so quota metering stays
 *   accurate even before a vendor's promo expires (prevents free-window abuse).
 * - Applies a conservative shadow rate for unpriced frontier TTS (`xiaomi_mimo:mimo-v2.6-tts`).
 * - Fails closed (`null`) for completely unregistered SKUs.
 */
export function estimateQuotaCostMicroUsd(params: {
  skuId: string;
  capability: QuotaCapability;
  estimatedUnits: number;
  estimatedOutputUnits?: number;
  cacheHit?: boolean;
}): number | null {
  if (params.cacheHit) return 0;
  if (
    params.capability === "tts_standard" ||
    params.capability === "mcp" ||
    params.skuId === "edge_tts:neural"
  ) {
    return 0;
  }

  const units = Math.max(0, Math.ceil(params.estimatedUnits));
  if (units === 0) return 0;

  const spec = EDGE_SKU_REGISTRY[params.skuId];
  if (!spec) {
    return null;
  }

  const effectiveUnitRate = Math.max(
    spec.unitPriceMicroUsd ?? 0,
    spec.postPromoUnitPriceMicroUsd ?? 0
  );

  let ratePerScale = effectiveUnitRate;
  if (ratePerScale <= 0) {
    if (params.capability === "tts_frontier") {
      ratePerScale = CONSERVATIVE_FRONTIER_TTS_SHADOW_RATE_MICROUSD_PER_1M;
    } else if (spec.billingTier === "zero_unit_cost") {
      return 0;
    } else {
      return null;
    }
  }

  const scale = Math.max(1, spec.unitScale);
  let total = Math.ceil((units * ratePerScale) / scale);

  if (params.estimatedOutputUnits && params.estimatedOutputUnits > 0) {
    const outSpec = EDGE_SKU_REGISTRY[`${params.skuId}:output`];
    if (outSpec) {
      const outRate = Math.max(
        outSpec.unitPriceMicroUsd ?? 0,
        outSpec.postPromoUnitPriceMicroUsd ?? 0
      );
      if (outRate > 0) {
        total += Math.ceil((Math.ceil(params.estimatedOutputUnits) * outRate) / Math.max(1, outSpec.unitScale));
      }
    }
  }

  return Math.max(1, total);
}

export function resolveRequiredUpgradeTier(
  currentTier: QuotaSubscriptionTier,
  capability: QuotaCapability
): PaidSubscriptionTier | null {
  if (currentTier === "pro") return null;
  if (capability === "tts_frontier") return "pro";
  if (capability === "tts_standard" || capability === "mcp") {
    return currentTier === "free" ? "plus" : null;
  }
  if (currentTier === "free") return "plus";
  return "pro";
}

export function utcPeriodAndDay(nowMs: number): {
  period: string;
  day: string;
  nextDayIso: string;
  nextDaySeconds: number;
  nextMonthIso: string;
  nextMonthSeconds: number;
} {
  const dt = new Date(nowMs);
  const year = dt.getUTCFullYear();
  const month = dt.getUTCMonth();
  const dayNum = dt.getUTCDate();

  const period = `${year}-${String(month + 1).padStart(2, "0")}`;
  const day = `${period}-${String(dayNum).padStart(2, "0")}`;

  const nextDayMs = Date.UTC(year, month, dayNum + 1, 0, 0, 0);
  const nextMonthMs = Date.UTC(year, month + 1, 1, 0, 0, 0);

  return {
    period,
    day,
    nextDayIso: new Date(nextDayMs).toISOString(),
    nextDaySeconds: Math.max(60, Math.ceil((nextDayMs - nowMs) / 1000)),
    nextMonthIso: new Date(nextMonthMs).toISOString(),
    nextMonthSeconds: Math.max(60, Math.ceil((nextMonthMs - nowMs) / 1000)),
  };
}

/**
 * Minimal storage interface satisfied by both Cloudflare Durable Object SQLite
 * (`this.ctx.storage.sql`) and our hermetic in-memory SQLite/table test driver.
 */
export interface QuotaLedgerStore {
  getTrialState(): { startedAtMs: number; expiresAtMs: number; trialDays: number } | null;
  insertTrialState(startedAtMs: number, expiresAtMs: number, trialDays: number): void;
  getCachedPaidTier(nowMs: number, environment?: PurchaseEnvironment): PaidSubscriptionTier | null;
  setCachedPaidTier(tier: PaidSubscriptionTier, expiresAtMs: number, environment?: PurchaseEnvironment): void;
  clearCachedPaidTier?(): void;
  releaseStaleReservations(cutoffMs: number, nowMs: number): void;
  sumActiveUsage(period: string, day: string): { dailyMicroUsd: number; monthlyMicroUsd: number };
  countTranslatedArticles?(period: string): number;
  hasTranslatedArticle?(period: string, articleKey: string): boolean;
  countMonthlyCapabilityUsage?(period: string, capability: QuotaCapability): number;
  sumMonthlyFrontierTtsMs?(period: string): number;
  getDailyMcpCount?(day: string): number;
  incrementDailyMcpCount?(day: string, nowMs: number): number;
  insertReservation(row: {
    reservationId: string;
    period: string;
    day: string;
    skuId: string;
    capability: QuotaCapability;
    tier: QuotaSubscriptionTier;
    estimatedUnits: number;
    reservedMicroUsd: number;
    estimatedDurationMs?: number;
    articleKey?: string | null;
    nowMs: number;
  }): void;
  reconcileReservation(params: {
    reservationId: string;
    succeeded: boolean;
    actualMicroUsd?: number;
    actualUnits?: number;
    actualAudioDurationMs?: number;
    nowMs: number;
  }): boolean;
}

/**
 * Pure, synchronous core ledger engine — runs atomically inside `UserQuotaLedgerDO`
 * and is 100% unit-testable in Node without network dependencies.
 */
export class UserQuotaLedgerCore {
  private readonly store: QuotaLedgerStore;
  private readonly basePolicies: Record<QuotaSubscriptionTier, TierQuotaPolicy>;

  constructor(
    store: QuotaLedgerStore,
    basePolicies: Record<QuotaSubscriptionTier, TierQuotaPolicy> = {
      free: { ...DEFAULT_TIER_QUOTA_POLICIES.free },
      trial: { ...DEFAULT_TIER_QUOTA_POLICIES.trial },
      plus: { ...DEFAULT_TIER_QUOTA_POLICIES.plus },
      pro: { ...DEFAULT_TIER_QUOTA_POLICIES.pro },
    }
  ) {
    this.store = store;
    this.basePolicies = basePolicies;
  }

  resolveEffectiveTier(params: {
    paidTier: PaidSubscriptionTier | null;
    isAuthenticated: boolean;
    nowMs: number;
  }): {
    effectiveTier: QuotaSubscriptionTier;
    trialStartedAtMs: number | null;
    trialExpiresAtMs: number | null;
    trialDaysRemaining: number;
  } {
    const existingTrial = this.store.getTrialState();

    if (params.paidTier === "pro" || params.paidTier === "plus") {
      return {
        effectiveTier: params.paidTier,
        trialStartedAtMs: existingTrial?.startedAtMs ?? null,
        trialExpiresAtMs: existingTrial?.expiresAtMs ?? null,
        trialDaysRemaining: 0,
      };
    }

    if (!params.isAuthenticated) {
      return {
        effectiveTier: "free",
        trialStartedAtMs: existingTrial?.startedAtMs ?? null,
        trialExpiresAtMs: existingTrial?.expiresAtMs ?? null,
        trialDaysRemaining: 0,
      };
    }

    if (existingTrial) {
      if (existingTrial.expiresAtMs > params.nowMs) {
        const remainingDays = Math.max(
          1,
          Math.ceil((existingTrial.expiresAtMs - params.nowMs) / 86_400_000)
        );
        return {
          effectiveTier: "trial",
          trialStartedAtMs: existingTrial.startedAtMs,
          trialExpiresAtMs: existingTrial.expiresAtMs,
          trialDaysRemaining: remainingDays,
        };
      }
      return {
        effectiveTier: "free",
        trialStartedAtMs: existingTrial.startedAtMs,
        trialExpiresAtMs: existingTrial.expiresAtMs,
        trialDaysRemaining: 0,
      };
    }

    if (params.paidTier === null) {
      return { effectiveTier: "free", trialStartedAtMs: null, trialExpiresAtMs: null, trialDaysRemaining: 0 };
    }
    // First authenticated request for this account: silently start one-time 7-day trial.
    const days = DEFAULT_TRIAL_DAYS;
    const expiresAtMs = params.nowMs + days * 86_400_000;
    this.store.insertTrialState(params.nowMs, expiresAtMs, days);
    return {
      effectiveTier: "trial",
      trialStartedAtMs: params.nowMs,
      trialExpiresAtMs: expiresAtMs,
      trialDaysRemaining: days,
    };
  }

  private policyFor(
    tier: QuotaSubscriptionTier,
    overrides?: Partial<Record<QuotaSubscriptionTier, Partial<TierQuotaPolicy>>>
  ): TierQuotaPolicy {
    const base = this.basePolicies[tier];
    const extra = overrides?.[tier];
    return extra ? { ...base, ...extra, tier } : base;
  }

  reserve(req: QuotaReservationRequest): QuotaReservationResult {
    const nowMs = req.nowMs ?? Date.now();
    const { period, day, nextDayIso, nextDaySeconds, nextMonthIso } = utcPeriodAndDay(nowMs);

    // Reclaim any abandoned in-flight reservations older than 5 minutes.
    this.store.releaseStaleReservations(nowMs - STALE_RESERVATION_TTL_MS, nowMs);

    const tierState = this.resolveEffectiveTier({
      paidTier: req.paidTier,
      isAuthenticated: req.isAuthenticated,
      nowMs,
    });
    const policy = this.policyFor(tierState.effectiveTier, req.policyOverrides);
    const usage = this.store.sumActiveUsage(period, day);

    if (req.paidTier === null && tierState.effectiveTier !== "trial") {
      return {
        allowed: false,
        status: 503,
        code: "MEMBERSHIP_UNAVAILABLE",
        effectiveTier: tierState.effectiveTier,
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
      };
    }

    // Tier entitlement gate: Free (non-trial) accounts cannot call Standard AI voices (Edge Neural).
    if (req.capability === "tts_standard" && !policy.allowStandardTts) {
      return {
        allowed: false,
        status: 402,
        code: "TIER_REQUIRED",
        reason: "STANDARD_TTS_REQUIRES_PLUS",
        message: "AI voices require ReaderPod Plus or Pro.",
        effectiveTier: tierState.effectiveTier,
        requiredTier: "plus",
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        resetAtIso: null,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
        fallbackToStandard: false,
      };
    }

    // Tier entitlement gate: Plus & Free cannot call Frontier AI voices (Fish Audio / MiMo).
    if (req.capability === "tts_frontier" && !policy.allowFrontierTts) {
      return {
        allowed: false,
        status: 402,
        code: "TIER_REQUIRED",
        reason: "FRONTIER_TTS_REQUIRES_PRO",
        message: policy.allowStandardTts
          ? "Frontier AI voices require ReaderPod Pro. Unlimited Standard AI voices remain available on Plus."
          : "Frontier AI voices require ReaderPod Pro.",
        effectiveTier: tierState.effectiveTier,
        requiredTier: "pro",
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        resetAtIso: null,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
        fallbackToStandard: policy.allowStandardTts,
      };
    }

    const requiredUpgradeTier = resolveRequiredUpgradeTier(tierState.effectiveTier, req.capability);

    // MCP (OAuth) daily invocation cap (5/day on Free; unlimited on Trial / Plus / Pro).
    if (req.capability === "mcp") {
      const mcpUsedDay = this.store.getDailyMcpCount?.(day) ?? 0;
      if (policy.dailyMcpLimit !== null && mcpUsedDay >= policy.dailyMcpLimit) {
        return {
          allowed: false,
          status: 429,
          code: "RATE_LIMITED",
          reason: "MCP_DAILY_LIMIT_EXCEEDED",
          message: `Daily MCP limit reached (${policy.dailyMcpLimit} requests/day on Free). Upgrade to ReaderPod Plus or Pro for unlimited MCP access.`,
          effectiveTier: tierState.effectiveTier,
          requiredTier: requiredUpgradeTier,
          estimatedMicroUsd: 0,
          dailyUsedMicroUsd: usage.dailyMicroUsd,
          dailyCapMicroUsd: policy.dailyMicroUsd,
          monthlyUsedMicroUsd: usage.monthlyMicroUsd,
          monthlyCapMicroUsd: policy.monthlyMicroUsd,
          retryAfterSeconds: nextDaySeconds,
          resetAtIso: nextDayIso,
          trialExpiresAtMs: tierState.trialExpiresAtMs,
          used: mcpUsedDay,
          limit: policy.dailyMcpLimit,
        };
      }
      const nextCount = this.store.incrementDailyMcpCount?.(day, nowMs) ?? mcpUsedDay + 1;
      return {
        allowed: true,
        status: 200,
        code: "OK",
        effectiveTier: tierState.effectiveTier,
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
        used: nextCount,
        limit: policy.dailyMcpLimit,
      };
    }

    const estimatedMicroUsd = estimateQuotaCostMicroUsd({
      skuId: req.skuId,
      capability: req.capability,
      estimatedUnits: req.estimatedUnits,
      estimatedOutputUnits: req.estimatedOutputUnits,
      cacheHit: req.cacheHit,
    });

    if (estimatedMicroUsd === null) {
      return {
        allowed: false,
        status: 403,
        code: "UNKNOWN_SKU",
        reason: "UNKNOWN_SKU",
        message: `Unregistered or unpriced model SKU: ${req.skuId}`,
        effectiveTier: tierState.effectiveTier,
        requiredTier: null,
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        resetAtIso: null,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
      };
    }

    // Zero-cost path (entitled Standard AI voices or R2 cache hit): allow with 0 budget consumed.
    if (estimatedMicroUsd === 0) {
      return {
        allowed: true,
        status: 200,
        code: "ZERO_COST_BYPASS",
        effectiveTier: tierState.effectiveTier,
        estimatedMicroUsd: 0,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
      };
    }

    const normalizedArticleKey = (req.articleKey || "").trim().slice(0, 256) || null;
    const estimatedDurationMs =
      req.capability === "tts_frontier"
        ? req.estimatedAudioDurationMs !== undefined
          ? Math.max(0, Math.ceil(req.estimatedAudioDurationMs))
          : estimateFrontierTtsDurationMs(req.estimatedUnits)
        : 0;

    // Capability-specific monthly caps (evaluated before micro-USD ceilings for clear product limits).
    if (req.skipCapabilityQuota !== true) {
      if (req.capability === "translation" && policy.monthlyTranslationArticleLimit !== null) {
        const alreadyCounted = normalizedArticleKey
          ? (this.store.hasTranslatedArticle?.(period, normalizedArticleKey) ?? false)
          : false;
        if (!alreadyCounted) {
          const usedArticles = this.store.countTranslatedArticles?.(period) ?? 0;
          if (usedArticles >= policy.monthlyTranslationArticleLimit) {
            const translationMessage =
              tierState.effectiveTier === "free"
                ? `Monthly translation limit reached (${policy.monthlyTranslationArticleLimit} articles/month). Upgrade to ReaderPod Plus for 150 articles/month.`
                : tierState.effectiveTier === "plus"
                  ? `Monthly translation limit reached (${policy.monthlyTranslationArticleLimit} articles/month). Upgrade to ReaderPod Pro for 500 articles/month.`
                  : tierState.effectiveTier === "trial"
                    ? `Trial translation limit reached (${policy.monthlyTranslationArticleLimit} articles/month). Subscribe to ReaderPod Plus or Pro to continue.`
                    : `Monthly translation limit reached (${policy.monthlyTranslationArticleLimit} articles/month). Your allowance resets next month.`;
            return {
              allowed: false,
              status: 402,
              code: "QUOTA_EXCEEDED",
              reason: "TRANSLATION_LIMIT_EXCEEDED",
              message: translationMessage,
              effectiveTier: tierState.effectiveTier,
              requiredTier: requiredUpgradeTier,
              estimatedMicroUsd,
              dailyUsedMicroUsd: usage.dailyMicroUsd,
              dailyCapMicroUsd: policy.dailyMicroUsd,
              monthlyUsedMicroUsd: usage.monthlyMicroUsd,
              monthlyCapMicroUsd: policy.monthlyMicroUsd,
              resetAtIso: nextMonthIso,
              trialExpiresAtMs: tierState.trialExpiresAtMs,
              used: usedArticles,
              limit: policy.monthlyTranslationArticleLimit,
            };
          }
        }
      }

      if (req.capability === "folio" && policy.monthlyFolioQueryLimit !== null) {
        const usedFolio = this.store.countMonthlyCapabilityUsage?.(period, "folio") ?? 0;
        if (usedFolio >= policy.monthlyFolioQueryLimit) {
          const folioMessage =
            tierState.effectiveTier === "free"
              ? `Monthly Folio AI limit reached (${policy.monthlyFolioQueryLimit} queries/month). Upgrade to ReaderPod Plus for 200 queries/month.`
              : tierState.effectiveTier === "plus"
                ? `Monthly Folio AI limit reached (${policy.monthlyFolioQueryLimit} queries/month). Upgrade to ReaderPod Pro for 600 queries/month.`
                : tierState.effectiveTier === "trial"
                  ? `Trial Folio AI limit reached (${policy.monthlyFolioQueryLimit} queries/month). Subscribe to ReaderPod Plus or Pro to continue.`
                  : `Monthly Folio AI limit reached (${policy.monthlyFolioQueryLimit} queries/month). Your allowance resets next month.`;
          return {
            allowed: false,
            status: 402,
            code: "QUOTA_EXCEEDED",
            reason: "FOLIO_LIMIT_EXCEEDED",
            message: folioMessage,
            effectiveTier: tierState.effectiveTier,
            requiredTier: requiredUpgradeTier,
            estimatedMicroUsd,
            dailyUsedMicroUsd: usage.dailyMicroUsd,
            dailyCapMicroUsd: policy.dailyMicroUsd,
            monthlyUsedMicroUsd: usage.monthlyMicroUsd,
            monthlyCapMicroUsd: policy.monthlyMicroUsd,
            resetAtIso: nextMonthIso,
            trialExpiresAtMs: tierState.trialExpiresAtMs,
            used: usedFolio,
            limit: policy.monthlyFolioQueryLimit,
          };
        }
      }

      if (req.capability === "tts_frontier" && policy.monthlyFrontierTtsSecondsLimit !== null) {
        const usedFrontierMs = this.store.sumMonthlyFrontierTtsMs?.(period) ?? 0;
        const limitMs = policy.monthlyFrontierTtsSecondsLimit * 1_000;
        if (usedFrontierMs + estimatedDurationMs > limitMs) {
          const usedSeconds = Math.ceil(usedFrontierMs / 1_000);
          const frontierMessage =
            tierState.effectiveTier === "pro"
              ? "Monthly Frontier AI voice allowance (5 hours) reached. Switching to unlimited Standard AI voices."
              : "Trial Frontier AI voice allowance reached. Unlimited Standard AI voices remain available.";
          return {
            allowed: false,
            status: 402,
            code: "QUOTA_EXCEEDED",
            reason: "FRONTIER_TTS_DURATION_EXCEEDED",
            message: frontierMessage,
            effectiveTier: tierState.effectiveTier,
            requiredTier: requiredUpgradeTier,
            estimatedMicroUsd,
            dailyUsedMicroUsd: usage.dailyMicroUsd,
            dailyCapMicroUsd: policy.dailyMicroUsd,
            monthlyUsedMicroUsd: usage.monthlyMicroUsd,
            monthlyCapMicroUsd: policy.monthlyMicroUsd,
            resetAtIso: nextMonthIso,
            trialExpiresAtMs: tierState.trialExpiresAtMs,
            used: usedSeconds,
            limit: policy.monthlyFrontierTtsSecondsLimit,
            fallbackToStandard: policy.allowStandardTts,
          };
        }
      }
    }

    // Monthly hard cap check (evaluated before daily so exhausted monthly pools never claim a midnight reset)
    if (usage.monthlyMicroUsd + estimatedMicroUsd > policy.monthlyMicroUsd) {
      const canFallbackStandard = req.capability === "tts_frontier" && policy.allowStandardTts;
      return {
        allowed: false,
        status: 402,
        code: "QUOTA_EXCEEDED",
        reason: "MONTHLY_QUOTA_EXCEEDED",
        message: policy.allowStandardTts
          ? "Monthly AI allowance reached. Unlimited Standard AI voices remain available."
          : "Monthly AI allowance reached. Upgrade to ReaderPod Plus or Pro for higher monthly limits.",
        effectiveTier: tierState.effectiveTier,
        requiredTier: requiredUpgradeTier,
        estimatedMicroUsd,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        resetAtIso: nextMonthIso,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
        ...(canFallbackStandard ? { fallbackToStandard: true } : {}),
      };
    }

    // Daily anti-abuse pacing / rate-limit cap check (resets at UTC midnight)
    if (usage.dailyMicroUsd + estimatedMicroUsd > policy.dailyMicroUsd) {
      const canFallbackStandard = req.capability === "tts_frontier" && policy.allowStandardTts;
      return {
        allowed: false,
        status: 429,
        code: "RATE_LIMITED",
        reason: "DAILY_QUOTA_EXCEEDED",
        message: policy.allowStandardTts
          ? "Daily AI allowance reached. Unlimited Standard AI voices remain available."
          : "Daily AI allowance reached. Upgrade to ReaderPod Plus or Pro for higher limits.",
        effectiveTier: tierState.effectiveTier,
        requiredTier: requiredUpgradeTier,
        estimatedMicroUsd,
        dailyUsedMicroUsd: usage.dailyMicroUsd,
        dailyCapMicroUsd: policy.dailyMicroUsd,
        monthlyUsedMicroUsd: usage.monthlyMicroUsd,
        monthlyCapMicroUsd: policy.monthlyMicroUsd,
        retryAfterSeconds: nextDaySeconds,
        resetAtIso: nextDayIso,
        trialExpiresAtMs: tierState.trialExpiresAtMs,
        ...(canFallbackStandard ? { fallbackToStandard: true } : {}),
      };
    }

    const reservationId = `qres_${nowMs}_${crypto.randomUUID().replace(/-/g, "").slice(0, 12)}`;
    const storedArticleKey =
      req.capability === "translation" && req.skipCapabilityQuota !== true
        ? normalizedArticleKey ?? `unkeyed:${reservationId}`
        : null;
    this.store.insertReservation({
      reservationId,
      period,
      day,
      skuId: req.skuId,
      capability: req.capability,
      tier: tierState.effectiveTier,
      estimatedUnits: Math.max(0, Math.ceil(req.estimatedUnits)),
      reservedMicroUsd: estimatedMicroUsd,
      estimatedDurationMs: req.skipCapabilityQuota === true ? 0 : estimatedDurationMs,
      articleKey: storedArticleKey,
      nowMs,
    });

    return {
      allowed: true,
      status: 200,
      code: "OK",
      reservationId,
      effectiveTier: tierState.effectiveTier,
      estimatedMicroUsd,
      dailyUsedMicroUsd: usage.dailyMicroUsd + estimatedMicroUsd,
      dailyCapMicroUsd: policy.dailyMicroUsd,
      monthlyUsedMicroUsd: usage.monthlyMicroUsd + estimatedMicroUsd,
      monthlyCapMicroUsd: policy.monthlyMicroUsd,
      trialExpiresAtMs: tierState.trialExpiresAtMs,
    };
  }

  reconcile(req: QuotaReconcileRequest): boolean {
    return this.store.reconcileReservation({
      reservationId: req.reservationId,
      succeeded: req.succeeded,
      actualMicroUsd: req.actualMicroUsd,
      actualUnits: req.actualUnits,
      actualAudioDurationMs: req.actualAudioDurationMs,
      nowMs: req.nowMs ?? Date.now(),
    });
  }

  status(params: {
    paidTier: PaidSubscriptionTier | null;
    isAuthenticated: boolean;
    nowMs?: number;
  }): QuotaStatusResponse {
    const nowMs = params.nowMs ?? Date.now();
    const { period, day, nextMonthIso } = utcPeriodAndDay(nowMs);
    this.store.releaseStaleReservations(nowMs - STALE_RESERVATION_TTL_MS, nowMs);

    const tierState = this.resolveEffectiveTier({
      paidTier: params.paidTier,
      isAuthenticated: params.isAuthenticated,
      nowMs,
    });
    const policy = this.policyFor(tierState.effectiveTier);
    const usage = this.store.sumActiveUsage(period, day);
    const translationUsedMonth = this.store.countTranslatedArticles?.(period) ?? 0;
    const folioUsedMonth = this.store.countMonthlyCapabilityUsage?.(period, "folio") ?? 0;
    const mcpUsedDay = this.store.getDailyMcpCount?.(day) ?? 0;
    const frontierTtsMsUsedMonth = this.store.sumMonthlyFrontierTtsMs?.(period) ?? 0;

    return {
      effectiveTier: tierState.effectiveTier,
      paidTier: params.paidTier,
      trialActive: tierState.effectiveTier === "trial",
      trialStartedAtMs: tierState.trialStartedAtMs,
      trialExpiresAtMs: tierState.trialExpiresAtMs,
      trialDaysRemaining: tierState.trialDaysRemaining,
      allowStandardTts: policy.allowStandardTts,
      frontierTtsAllowed: policy.allowFrontierTts,
      dailyUsedMicroUsd: usage.dailyMicroUsd,
      dailyCapMicroUsd: policy.dailyMicroUsd,
      monthlyUsedMicroUsd: usage.monthlyMicroUsd,
      monthlyCapMicroUsd: policy.monthlyMicroUsd,
      translationUsedMonth,
      translationLimitMonth: policy.monthlyTranslationArticleLimit,
      folioUsedMonth,
      folioLimitMonth: policy.monthlyFolioQueryLimit,
      mcpUsedDay,
      mcpLimitDay: policy.dailyMcpLimit,
      frontierTtsSecondsUsedMonth: Math.ceil(frontierTtsMsUsedMonth / 1_000),
      frontierTtsSecondsLimitMonth: policy.monthlyFrontierTtsSecondsLimit,
      period,
      resetAtIso: nextMonthIso,
    };
  }
}

class SqliteQuotaLedgerStore implements QuotaLedgerStore {
  private readonly sql: SqlStorage;

  constructor(sql: SqlStorage) {
    this.sql = sql;
  }

  initSchema(): void {
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS trial_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        started_at_ms INTEGER NOT NULL,
        expires_at_ms INTEGER NOT NULL,
        trial_days INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS tier_cache (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        paid_tier TEXT NOT NULL,
        expires_at_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS quota_reservations (
        reservation_id TEXT PRIMARY KEY,
        period TEXT NOT NULL,
        day TEXT NOT NULL,
        sku_id TEXT NOT NULL,
        capability TEXT NOT NULL,
        tier TEXT NOT NULL,
        estimated_units INTEGER NOT NULL,
        actual_units INTEGER,
        reserved_microusd INTEGER NOT NULL,
        settled_microusd INTEGER,
        estimated_duration_ms INTEGER NOT NULL DEFAULT 0,
        actual_duration_ms INTEGER,
        article_key TEXT,
        status TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_quota_res_period_status
        ON quota_reservations(period, status);
      CREATE INDEX IF NOT EXISTS idx_quota_res_day_status
        ON quota_reservations(day, status);
      CREATE INDEX IF NOT EXISTS idx_quota_res_period_cap_status
        ON quota_reservations(period, capability, status);
      CREATE TABLE IF NOT EXISTS translation_monthly_articles (
        period TEXT NOT NULL,
        article_key TEXT NOT NULL,
        first_reservation_id TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL,
        PRIMARY KEY (period, article_key)
      );
      CREATE INDEX IF NOT EXISTS idx_translation_articles_period_status
        ON translation_monthly_articles(period, status);
      CREATE TABLE IF NOT EXISTS mcp_daily_invocations (
        day TEXT PRIMARY KEY,
        count INTEGER NOT NULL DEFAULT 0,
        updated_at_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS source_refresh_cooldown (
        feed_source_id TEXT PRIMARY KEY,
        last_triggered_at_ms INTEGER NOT NULL,
        triggered_by_user_id TEXT NOT NULL
      );
    `);

    // Idempotent online column migration for pre-existing production Durable Objects.
    const existingCols = new Set(
      this.sql
        .exec<{ name: string }>("SELECT name FROM pragma_table_info('quota_reservations')")
        .toArray()
        .map((row) => String(row.name))
    );
    if (existingCols.size > 0) {
      if (!existingCols.has("estimated_duration_ms")) {
        this.sql.exec("ALTER TABLE quota_reservations ADD COLUMN estimated_duration_ms INTEGER NOT NULL DEFAULT 0");
      }
      if (!existingCols.has("actual_duration_ms")) {
        this.sql.exec("ALTER TABLE quota_reservations ADD COLUMN actual_duration_ms INTEGER");
      }
      if (!existingCols.has("article_key")) {
        this.sql.exec("ALTER TABLE quota_reservations ADD COLUMN article_key TEXT");
      }
    }
  }

  getTrialState(): { startedAtMs: number; expiresAtMs: number; trialDays: number } | null {
    const rows = this.sql
      .exec<{ started_at_ms: number; expires_at_ms: number; trial_days: number }>(
        "SELECT started_at_ms, expires_at_ms, trial_days FROM trial_state WHERE id = 1"
      )
      .toArray();
    if (!rows.length) return null;
    return {
      startedAtMs: Number(rows[0].started_at_ms),
      expiresAtMs: Number(rows[0].expires_at_ms),
      trialDays: Number(rows[0].trial_days),
    };
  }

  insertTrialState(startedAtMs: number, expiresAtMs: number, trialDays: number): void {
    this.sql.exec(
      "INSERT OR IGNORE INTO trial_state (id, started_at_ms, expires_at_ms, trial_days) VALUES (1, ?, ?, ?)",
      startedAtMs,
      expiresAtMs,
      trialDays
    );
  }

  getCachedPaidTier(nowMs: number, environment?: PurchaseEnvironment): PaidSubscriptionTier | null {
    const rows = this.sql
      .exec<{ paid_tier: string; expires_at_ms: number }>(
        "SELECT paid_tier, expires_at_ms FROM tier_cache WHERE id = 1"
      )
      .toArray();
    if (!rows.length || Number(rows[0].expires_at_ms) <= nowMs) return null;
    const raw = rows[0].paid_tier;
    // Preserve the existing one-row SQLite cache. Old and differently scoped values are
    // cache misses, including if a version without V2 ever reads this row as a rollback.
    if (environment) {
      const prefix = `v2:${environment}:`;
      if (!raw.startsWith(prefix)) return null;
      const tier = raw.slice(prefix.length);
      return tier === "pro" || tier === "plus" || tier === "free" ? tier : null;
    }
    if (raw === "pro" || raw === "plus" || raw === "free") return raw;
    return null;
  }

  setCachedPaidTier(tier: PaidSubscriptionTier, expiresAtMs: number, environment?: PurchaseEnvironment): void {
    this.sql.exec(
      "INSERT OR REPLACE INTO tier_cache (id, paid_tier, expires_at_ms) VALUES (1, ?, ?)",
      environment ? `v2:${environment}:${tier}` : tier,
      expiresAtMs
    );
  }

  clearCachedPaidTier(): void {
    this.sql.exec("DELETE FROM tier_cache WHERE id = 1");
  }

  releaseStaleReservations(cutoffMs: number, nowMs: number): void {
    this.sql.exec(
      "UPDATE quota_reservations SET status = 'released', settled_microusd = 0, actual_duration_ms = 0, updated_at_ms = ? WHERE status = 'reserved' AND created_at_ms < ?",
      nowMs,
      cutoffMs
    );
    this.sql.exec(
      `DELETE FROM translation_monthly_articles
       WHERE status = 'reserved'
         AND created_at_ms < ?
         AND NOT EXISTS (
           SELECT 1 FROM quota_reservations qr
           WHERE qr.period = translation_monthly_articles.period
             AND qr.capability = 'translation'
             AND qr.article_key = translation_monthly_articles.article_key
             AND qr.status IN ('reserved', 'settled')
         )`,
      cutoffMs
    );
  }

  sumActiveUsage(period: string, day: string): { dailyMicroUsd: number; monthlyMicroUsd: number } {
    const monthRows = this.sql
      .exec<{ total: number | null }>(
        "SELECT COALESCE(SUM(CASE WHEN status = 'settled' THEN COALESCE(settled_microusd, reserved_microusd) WHEN status = 'reserved' THEN reserved_microusd ELSE 0 END), 0) AS total FROM quota_reservations WHERE period = ? AND status IN ('reserved', 'settled')",
        period
      )
      .toArray();
    const dayRows = this.sql
      .exec<{ total: number | null }>(
        "SELECT COALESCE(SUM(CASE WHEN status = 'settled' THEN COALESCE(settled_microusd, reserved_microusd) WHEN status = 'reserved' THEN reserved_microusd ELSE 0 END), 0) AS total FROM quota_reservations WHERE day = ? AND status IN ('reserved', 'settled')",
        day
      )
      .toArray();
    return {
      dailyMicroUsd: Number(dayRows[0]?.total ?? 0),
      monthlyMicroUsd: Number(monthRows[0]?.total ?? 0),
    };
  }

  countTranslatedArticles(period: string): number {
    const rows = this.sql
      .exec<{ count: number | null }>(
        "SELECT COUNT(*) AS count FROM translation_monthly_articles WHERE period = ? AND status IN ('reserved', 'settled')",
        period
      )
      .toArray();
    return Number(rows[0]?.count ?? 0);
  }

  hasTranslatedArticle(period: string, articleKey: string): boolean {
    const rows = this.sql
      .exec<{ found: number }>(
        "SELECT 1 AS found FROM translation_monthly_articles WHERE period = ? AND article_key = ? AND status IN ('reserved', 'settled') LIMIT 1",
        period,
        articleKey
      )
      .toArray();
    return rows.length > 0;
  }

  countMonthlyCapabilityUsage(period: string, capability: QuotaCapability): number {
    const rows = this.sql
      .exec<{ count: number | null }>(
        "SELECT COUNT(*) AS count FROM quota_reservations WHERE period = ? AND capability = ? AND status IN ('reserved', 'settled')",
        period,
        capability
      )
      .toArray();
    return Number(rows[0]?.count ?? 0);
  }

  sumMonthlyFrontierTtsMs(period: string): number {
    const rows = this.sql
      .exec<{ total_ms: number | null }>(
        "SELECT COALESCE(SUM(CASE WHEN status = 'settled' THEN COALESCE(actual_duration_ms, estimated_duration_ms) WHEN status = 'reserved' THEN estimated_duration_ms ELSE 0 END), 0) AS total_ms FROM quota_reservations WHERE period = ? AND capability = 'tts_frontier' AND status IN ('reserved', 'settled')",
        period
      )
      .toArray();
    return Number(rows[0]?.total_ms ?? 0);
  }

  getDailyMcpCount(day: string): number {
    const rows = this.sql
      .exec<{ count: number | null }>(
        "SELECT count FROM mcp_daily_invocations WHERE day = ?",
        day
      )
      .toArray();
    return Number(rows[0]?.count ?? 0);
  }

  incrementDailyMcpCount(day: string, nowMs: number): number {
    this.sql.exec(
      `INSERT INTO mcp_daily_invocations (day, count, updated_at_ms)
       VALUES (?, 1, ?)
       ON CONFLICT(day) DO UPDATE SET
         count = mcp_daily_invocations.count + 1,
         updated_at_ms = excluded.updated_at_ms`,
      day,
      nowMs
    );
    return this.getDailyMcpCount(day);
  }

  insertReservation(row: {
    reservationId: string;
    period: string;
    day: string;
    skuId: string;
    capability: QuotaCapability;
    tier: QuotaSubscriptionTier;
    estimatedUnits: number;
    reservedMicroUsd: number;
    estimatedDurationMs?: number;
    articleKey?: string | null;
    nowMs: number;
  }): void {
    const estimatedDurationMs = Math.max(0, Math.round(row.estimatedDurationMs ?? 0));
    const articleKey = row.articleKey ?? null;
    this.sql.exec(
      `INSERT INTO quota_reservations (
        reservation_id, period, day, sku_id, capability, tier,
        estimated_units, actual_units, reserved_microusd, settled_microusd,
        estimated_duration_ms, actual_duration_ms, article_key,
        status, created_at_ms, updated_at_ms
      ) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, ?, NULL, ?, 'reserved', ?, ?)`,
      row.reservationId,
      row.period,
      row.day,
      row.skuId,
      row.capability,
      row.tier,
      row.estimatedUnits,
      row.reservedMicroUsd,
      estimatedDurationMs,
      articleKey,
      row.nowMs,
      row.nowMs
    );
    if (row.capability === "translation" && articleKey) {
      this.sql.exec(
        `INSERT OR IGNORE INTO translation_monthly_articles (
          period, article_key, first_reservation_id, status, created_at_ms, updated_at_ms
        ) VALUES (?, ?, ?, 'reserved', ?, ?)`,
        row.period,
        articleKey,
        row.reservationId,
        row.nowMs,
        row.nowMs
      );
    }
  }

  reconcileReservation(params: {
    reservationId: string;
    succeeded: boolean;
    actualMicroUsd?: number;
    actualUnits?: number;
    actualAudioDurationMs?: number;
    nowMs: number;
  }): boolean {
    const rows = this.sql
      .exec<{
        reserved_microusd: number;
        status: string;
        period: string;
        capability: string;
        estimated_duration_ms: number;
        article_key: string | null;
      }>(
        "SELECT reserved_microusd, status, period, capability, estimated_duration_ms, article_key FROM quota_reservations WHERE reservation_id = ?",
        params.reservationId
      )
      .toArray();
    if (!rows.length || rows[0].status !== "reserved") {
      return false;
    }
    const existing = rows[0];
    const finalStatus = params.succeeded ? "settled" : "released";
    const settledMicroUsd = params.succeeded
      ? Math.max(0, Math.round(params.actualMicroUsd ?? Number(existing.reserved_microusd)))
      : 0;
    const actualUnits = params.actualUnits !== undefined ? Math.max(0, Math.round(params.actualUnits)) : null;
    const actualDurationMs = params.succeeded
      ? params.actualAudioDurationMs !== undefined
        ? Math.max(0, Math.round(params.actualAudioDurationMs))
        : params.actualUnits !== undefined && existing.capability === "tts_frontier"
          ? estimateFrontierTtsDurationMs(params.actualUnits)
          : Number(existing.estimated_duration_ms ?? 0)
      : 0;

    this.sql.exec(
      "UPDATE quota_reservations SET status = ?, settled_microusd = ?, actual_units = ?, actual_duration_ms = ?, updated_at_ms = ? WHERE reservation_id = ?",
      finalStatus,
      settledMicroUsd,
      actualUnits,
      actualDurationMs,
      params.nowMs,
      params.reservationId
    );

    if (existing.capability === "translation" && existing.article_key) {
      if (params.succeeded) {
        this.sql.exec(
          "UPDATE translation_monthly_articles SET status = 'settled', updated_at_ms = ? WHERE period = ? AND article_key = ?",
          params.nowMs,
          existing.period,
          existing.article_key
        );
      } else {
        const remaining = this.sql
          .exec<{ count: number | null }>(
            "SELECT COUNT(*) AS count FROM quota_reservations WHERE period = ? AND capability = 'translation' AND article_key = ? AND status IN ('reserved', 'settled')",
            existing.period,
            existing.article_key
          )
          .toArray();
        if (Number(remaining[0]?.count ?? 0) === 0) {
          this.sql.exec(
            "DELETE FROM translation_monthly_articles WHERE period = ? AND article_key = ? AND status = 'reserved'",
            existing.period,
            existing.article_key
          );
        }
      }
    }
    return true;
  }

  acquireSourceRefreshCooldown(params: {
    feedSourceId: string;
    userId: string;
    cooldownSeconds: number;
    nowMs: number;
  }): SourceRefreshCooldownAcquireResult {
    const cooldownMs = params.cooldownSeconds * 1000;
    const rows = this.sql
      .exec<{ last_triggered_at_ms: number; triggered_by_user_id: string }>(
        "SELECT last_triggered_at_ms, triggered_by_user_id FROM source_refresh_cooldown WHERE feed_source_id = ?",
        params.feedSourceId
      )
      .toArray();
    if (rows.length > 0) {
      const lastTriggeredAtMs = Number(rows[0].last_triggered_at_ms);
      if (Number.isFinite(lastTriggeredAtMs) && params.nowMs - lastTriggeredAtMs < cooldownMs) {
        if (params.nowMs < lastTriggeredAtMs) {
          // Backward clock jump or future-skewed row: cap retry_after_seconds/next_allowed_at
          // to cooldownSeconds and re-anchor last_triggered_at_ms to nowMs so a future timestamp
          // can never wedge this source beyond one cooldown window.
          this.sql.exec(
            "UPDATE source_refresh_cooldown SET last_triggered_at_ms = ? WHERE feed_source_id = ?",
            params.nowMs,
            params.feedSourceId
          );
          const boundedNextAllowedAtMs = params.nowMs + cooldownMs;
          return {
            allowed: false,
            retry_after_seconds: params.cooldownSeconds,
            next_allowed_at: new Date(boundedNextAllowedAtMs).toISOString(),
          };
        }
        const nextAllowedAtMs = lastTriggeredAtMs + cooldownMs;
        const retryAfterSeconds = Math.min(
          params.cooldownSeconds,
          Math.max(1, Math.ceil((nextAllowedAtMs - params.nowMs) / 1000))
        );
        return {
          allowed: false,
          retry_after_seconds: retryAfterSeconds,
          next_allowed_at: new Date(nextAllowedAtMs).toISOString(),
        };
      }
    }
    this.sql.exec(
      `INSERT INTO source_refresh_cooldown (feed_source_id, last_triggered_at_ms, triggered_by_user_id)
       VALUES (?, ?, ?)
       ON CONFLICT(feed_source_id) DO UPDATE SET
         last_triggered_at_ms = excluded.last_triggered_at_ms,
         triggered_by_user_id = excluded.triggered_by_user_id`,
      params.feedSourceId,
      params.nowMs,
      params.userId
    );
    return {
      allowed: true,
      next_allowed_at: new Date(params.nowMs + cooldownMs).toISOString(),
      triggered_at_ms: params.nowMs,
    };
  }

  releaseSourceRefreshCooldown(params: {
    feedSourceId: string;
    userId: string;
    lastTriggeredAtMs: number;
  }): boolean {
    const rows = this.sql
      .exec<{ last_triggered_at_ms: number; triggered_by_user_id: string }>(
        "SELECT last_triggered_at_ms, triggered_by_user_id FROM source_refresh_cooldown WHERE feed_source_id = ?",
        params.feedSourceId
      )
      .toArray();
    if (
      !rows.length ||
      Number(rows[0].last_triggered_at_ms) !== params.lastTriggeredAtMs ||
      rows[0].triggered_by_user_id !== params.userId
    ) {
      return false;
    }
    this.sql.exec(
      `DELETE FROM source_refresh_cooldown
       WHERE feed_source_id = ?
         AND last_triggered_at_ms = ?
         AND triggered_by_user_id = ?`,
      params.feedSourceId,
      params.lastTriggeredAtMs,
      params.userId
    );
    return true;
  }
}

/**
 * Cloudflare Durable Object persisted in SQLite (`new_sqlite_classes: ["UserQuotaLedgerDO"]`).
 * Exposes internal HTTP JSON routes (`POST /reserve`, `POST /reconcile`, `POST /status`, `POST /tier-cache`)
 * so both Workers runtime and unit-test mocks communicate with identical strongly typed contracts.
 */
export class UserQuotaLedgerDO extends DurableObject<QuotaLedgerEnv> {
  private readonly sqliteStore: SqliteQuotaLedgerStore;
  private readonly core: UserQuotaLedgerCore;

  constructor(ctx: DurableObjectState, env: QuotaLedgerEnv) {
    super(ctx, env);
    this.sqliteStore = new SqliteQuotaLedgerStore(ctx.storage.sql);
    this.core = new UserQuotaLedgerCore(this.sqliteStore, resolveQuotaPoliciesFromEnv(env));
    ctx.blockConcurrencyWhile(async () => {
      this.runAtomic(() => this.sqliteStore.initSchema());
    });
  }

  private runAtomic<T>(fn: () => T): T {
    return typeof this.ctx.storage.transactionSync === "function"
      ? this.ctx.storage.transactionSync(fn)
      : fn();
  }

  private jsonResponse(body: unknown, status = 200): Response {
    const headers: Record<string, string> = {};
    const degradedReason = getQuotaDegradedReason(this.env);
    if (degradedReason) {
      headers[QUOTA_DEGRADED_HEADER] = degradedReason;
    }
    return Response.json(body, { status, headers });
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (request.method !== "POST") {
      return this.jsonResponse({ error: "method_not_allowed" }, 405);
    }

    try {
      if (url.pathname === "/reserve" || url.pathname === EXISTING_TRIAL_RESERVE_PATH) {
        const body = (await request.json()) as QuotaReservationRequest;
        if (url.pathname === "/reserve" && body.paidTier == null) return quotaMembershipUnavailable(this.env);
        const result = this.runAtomic(() =>
          this.core.reserve({
            ...body,
            paidTier: url.pathname === EXISTING_TRIAL_RESERVE_PATH ? null : body.paidTier,
          })
        );
        return this.jsonResponse(result, 200);
      }
      if (url.pathname === "/reconcile") {
        const body = (await request.json()) as QuotaReconcileRequest;
        const updated = this.runAtomic(() => this.core.reconcile(body));
        return this.jsonResponse({ updated }, 200);
      }
      if (url.pathname === "/status" || url.pathname === EXISTING_TRIAL_STATUS_PATH) {
        const body = (await request.json()) as {
          paidTier: PaidSubscriptionTier | null;
          isAuthenticated: boolean;
          nowMs?: number;
        };
        if (url.pathname === "/status" && body.paidTier == null) return quotaMembershipUnavailable(this.env);
        const status = this.runAtomic(() =>
          this.core.status({
            ...body,
            paidTier: url.pathname === EXISTING_TRIAL_STATUS_PATH ? null : body.paidTier,
          })
        );
        return this.jsonResponse(status, 200);
      }
      const v2Cache = url.pathname.startsWith("/tier-cache-v2/");
      if (url.pathname === "/tier-cache/get" || url.pathname === "/tier-cache-v2/get") {
        const body = (await request.json()) as { nowMs?: number; environment?: PurchaseEnvironment };
        const environment = v2Cache ? body.environment : undefined;
        if (v2Cache && environment !== "production" && environment !== "sandbox") {
          return this.jsonResponse({ error: "invalid_purchase_environment" }, 400);
        }
        const tier = this.sqliteStore.getCachedPaidTier(body.nowMs ?? Date.now(), environment);
        return this.jsonResponse({ paidTier: tier }, 200);
      }
      if (url.pathname === "/tier-cache/set" || url.pathname === "/tier-cache-v2/set") {
        const body = (await request.json()) as {
          paidTier: PaidSubscriptionTier;
          ttlMs?: number;
          nowMs?: number;
          environment?: PurchaseEnvironment;
        };
        const environment = v2Cache ? body.environment : undefined;
        const validTier = body.paidTier === "pro" || body.paidTier === "plus" || body.paidTier === "free";
        if (v2Cache && ((environment !== "production" && environment !== "sandbox") || !validTier)) {
          return this.jsonResponse({ error: "invalid_v2_cache_receipt" }, 400);
        }
        const nowMs = body.nowMs ?? Date.now();
        const defaultTtl = body.paidTier === "pro" ? TIER_CACHE_TTL_MS : NON_PRO_TIER_CACHE_TTL_MS;
        this.sqliteStore.setCachedPaidTier(body.paidTier, nowMs + (body.ttlMs ?? defaultTtl), environment);
        return this.jsonResponse({ ok: true }, 200);
      }
      if (url.pathname === "/tier-cache/delete" || url.pathname === "/tier-cache-v2/delete") {
        this.sqliteStore.clearCachedPaidTier();
        return this.jsonResponse({ ok: true }, 200);
      }
      if (url.pathname === FEED_REFRESH_COOLDOWN_ACQUIRE_PATH) {
        const rawBody: unknown = await request.json();
        if (!rawBody || typeof rawBody !== "object" || Array.isArray(rawBody)) {
          return this.jsonResponse(
            { error: "invalid_cooldown_request", message: "JSON object payload is required." },
            400
          );
        }
        const body = rawBody as Partial<SourceRefreshCooldownAcquireRequest>;
        const feedSourceId =
          typeof body.feed_source_id === "string" ? body.feed_source_id.trim() : "";
        const userId = typeof body.user_id === "string" ? body.user_id.trim() : "";
        if (!feedSourceId || !userId) {
          return this.jsonResponse(
            { error: "invalid_cooldown_request", message: "feed_source_id and user_id are required." },
            400
          );
        }
        const rawCooldown = body.cooldown_seconds;
        let cooldownSeconds: number = DEFAULT_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS;
        if (rawCooldown !== undefined) {
          if (typeof rawCooldown !== "number" || !Number.isFinite(rawCooldown) || rawCooldown <= 0) {
            return this.jsonResponse(
              { error: "invalid_cooldown_seconds", message: "cooldown_seconds must be a positive number." },
              400
            );
          }
          cooldownSeconds = Math.min(
            MAX_PRO_MANUAL_FEED_REFRESH_COOLDOWN_SECONDS,
            Math.max(1, Math.floor(rawCooldown))
          );
        }
        const rawNowMs = body.now_ms;
        let nowMs: number;
        if (rawNowMs === undefined) {
          nowMs = Date.now();
        } else if (typeof rawNowMs !== "number" || !Number.isFinite(rawNowMs) || rawNowMs <= 0) {
          return this.jsonResponse(
            { error: "invalid_now_ms", message: "now_ms must be a positive timestamp." },
            400
          );
        } else {
          nowMs = Math.floor(rawNowMs);
        }

        const result = this.runAtomic(() =>
          this.sqliteStore.acquireSourceRefreshCooldown({
            feedSourceId,
            userId,
            cooldownSeconds,
            nowMs,
          })
        );
        if (!result.allowed) {
          const headers: Record<string, string> = {
            "Cache-Control": "no-store",
            "Retry-After": String(result.retry_after_seconds),
          };
          const degradedReason = getQuotaDegradedReason(this.env);
          if (degradedReason) {
            headers[QUOTA_DEGRADED_HEADER] = degradedReason;
          }
          return Response.json(result, { status: 429, headers });
        }
        return this.jsonResponse(result, 200);
      }
      if (url.pathname === FEED_REFRESH_COOLDOWN_RELEASE_PATH) {
        const rawBody: unknown = await request.json();
        if (!rawBody || typeof rawBody !== "object" || Array.isArray(rawBody)) {
          return this.jsonResponse(
            { error: "invalid_release_request", message: "JSON object payload is required." },
            400
          );
        }
        const body = rawBody as Partial<SourceRefreshCooldownReleaseRequest>;
        const feedSourceId =
          typeof body.feed_source_id === "string" ? body.feed_source_id.trim() : "";
        const userId = typeof body.user_id === "string" ? body.user_id.trim() : "";
        const rawLastTriggeredAtMs = body.last_triggered_at_ms;
        if (
          !feedSourceId ||
          !userId ||
          typeof rawLastTriggeredAtMs !== "number" ||
          !Number.isFinite(rawLastTriggeredAtMs) ||
          rawLastTriggeredAtMs <= 0
        ) {
          return this.jsonResponse(
            {
              error: "invalid_release_request",
              message: "feed_source_id, user_id, and positive last_triggered_at_ms are required.",
            },
            400
          );
        }
        const lastTriggeredAtMs = Math.floor(rawLastTriggeredAtMs);
        const released = this.runAtomic(() =>
          this.sqliteStore.releaseSourceRefreshCooldown({
            feedSourceId,
            userId,
            lastTriggeredAtMs,
          })
        );
        return this.jsonResponse({ released }, 200);
      }
      return this.jsonResponse({ error: "not_found" }, 404);
    } catch (err) {
      return this.jsonResponse(
        {
          error: "quota_do_error",
          message: err instanceof Error ? err.message : "Quota ledger error",
        },
        500
      );
    }
  }
}

export function resolveQuotaStub(
  env: QuotaLedgerEnv,
  ledgerKey: string
): DurableObjectStub | null {
  if (!env.USER_QUOTA_LEDGER) return null;
  // Keep existing production account records. A separately configured sandbox may share
  // the binding, but never its trial, paid-tier cache, or consumption counters.
  const name = revenueCatPurchaseEnvironment(env) === "sandbox" ? `sandbox:${ledgerKey}` : ledgerKey;
  const id = env.USER_QUOTA_LEDGER.idFromName(name);
  return env.USER_QUOTA_LEDGER.get(id);
}

/**
 * Immediately clears both the in-isolate short cache and the user's DO SQLite tier cache.
 * Called on `/v1/sync/entitlements/sync`, `/v1/quota/me?refresh=1`, and verified RevenueCat webhooks.
 */
export async function invalidateQuotaTierCache(
  env: QuotaLedgerEnv,
  userId?: string
): Promise<void> {
  const environment = revenueCatPurchaseEnvironment(env);
  invalidateShortPaidTierCache(userId, userId ? environment : undefined);
  if (!userId) return;
  const stub = resolveQuotaStub(env, `user:${userId}`);
  if (!stub) return;
  await stub.fetch("https://quota-do.internal/tier-cache-v2/delete", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ environment }),
  }).catch(() => undefined);
}

/**
 * Resolves a user's authoritative paid tier (`free` | `plus` | `pro`) with zero client spoofing:
 * 1. Trusts `X-ReaderPod-Verified-Tier` ONLY when accompanied by a valid internal worker secret.
 * 2. Checks the DO SQLite tier cache (5m for active Pro, 120s for V2 non-Pro free/plus verdicts,
 *    busted immediately on `/v1/sync/entitlements/sync`, `/v1/quota/me?refresh=1`, and webhooks).
 * 3. Unknown / live RevenueCat errors are NEVER cached and fail closed (`null` -> 503).
 */
export async function resolveAuthoritativePaidTier(params: {
  env: QuotaLedgerEnv;
  stub: DurableObjectStub;
  userId?: string;
  trustedWorkerTierHeader?: string | null;
  revenueCatFetcher?: (url: string, init: RequestInit) => Promise<Response>;
  nowMs?: number;
  allowShortNonProCache?: boolean;
  forceRefresh?: boolean;
}): Promise<PaidSubscriptionTier | null> {
  const trusted = (params.trustedWorkerTierHeader || "").trim().toLowerCase();
  if (trusted === "pro" || trusted === "plus" || trusted === "free") {
    return trusted;
  }

  if (!params.userId) {
    return "free";
  }

  const nowMs = params.nowMs ?? Date.now();
  const environment = revenueCatPurchaseEnvironment(params.env);
  const forceRefresh = params.forceRefresh === true;
  const allowShortCache = !forceRefresh && params.allowShortNonProCache === true;
  const allowDoNonProCache = !forceRefresh && params.allowShortNonProCache !== false;
  if (revenueCatV2Enabled(params.env)) {
    const readKey = params.env.REVENUECAT_DJANGO_READ_ONLY_API_KEY?.trim();
    if (!readKey) {
      shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
      return null;
    }
    if (forceRefresh) {
      shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
      await params.stub.fetch("https://quota-do.internal/tier-cache-v2/delete", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ environment }),
      }).catch(() => undefined);
    } else {
      try {
        const cached = await params.stub.fetch("https://quota-do.internal/tier-cache-v2/get", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ nowMs, environment }),
        });
        if (cached.ok) {
          const cachedTier = ((await cached.json()) as { paidTier?: string }).paidTier;
          if (cachedTier === "pro") {
            shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
            return "pro";
          }
          if ((cachedTier === "plus" || cachedTier === "free") && allowDoNonProCache) {
            return cachedTier;
          }
        }
      } catch { /* A cache miss does not change authority. */ }
      if (allowShortCache) {
        const shortHit = readShortNonProTierCache("v2", environment, params.userId, nowMs);
        if (shortHit !== null) return shortHit;
      } else {
        shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
      }
    }
    const membership = await verifiedRevenueCatMembership(
      params.userId, readKey, environment, params.revenueCatFetcher,
    );
    if (!membership) {
      shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
      return null;
    }
    const expiresAt = membership.expires_at ? Date.parse(membership.expires_at) : 0;
    const cacheForMs = Math.min(TIER_CACHE_TTL_MS, expiresAt - nowMs);
    if (membership.tier === "pro") {
      shortNonProTierCache.delete(shortNonProCacheKey("v2", environment, params.userId));
      if (membership.status === "active" && cacheForMs > 0) {
        await params.stub.fetch("https://quota-do.internal/tier-cache-v2/set", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ paidTier: membership.tier, ttlMs: cacheForMs, nowMs, environment }),
        }).catch(() => undefined);
      }
    } else if (allowDoNonProCache) {
      const nonProTtlMs =
        membership.tier === "plus" && expiresAt > 0
          ? Math.min(NON_PRO_TIER_CACHE_TTL_MS, expiresAt - nowMs)
          : NON_PRO_TIER_CACHE_TTL_MS;
      if (
        (membership.tier === "free" || membership.status === "active") &&
        nonProTtlMs > 0
      ) {
        await params.stub.fetch("https://quota-do.internal/tier-cache-v2/set", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ paidTier: membership.tier, ttlMs: nonProTtlMs, nowMs, environment }),
        }).catch(() => undefined);
      }
      if (allowShortCache) {
        writeShortNonProTierCache("v2", environment, params.userId, membership.tier, nowMs);
      }
    } else {
      await params.stub.fetch("https://quota-do.internal/tier-cache-v2/delete", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ environment }),
      }).catch(() => undefined);
    }
    return membership.tier;
  }

  const rcSecret = (params.env.REVENUECAT_SECRET_API_KEY || "").trim();
  // Old V1 cache rows have no environment. Never consume or repopulate them on rollback.
  if (!rcSecret) {
    shortNonProTierCache.delete(shortNonProCacheKey("v1", environment, params.userId));
    return null;
  }
  if (allowShortCache) {
    const shortHit = readShortNonProTierCache("v1", environment, params.userId, nowMs);
    if (shortHit !== null) return shortHit;
  } else {
    shortNonProTierCache.delete(shortNonProCacheKey("v1", environment, params.userId));
  }
  try {
    const fetcher = params.revenueCatFetcher ?? fetch;
    const response = await fetcher(
      `https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(params.userId)}`,
      {
        method: "GET",
        headers: { Authorization: `Bearer ${rcSecret}`, Accept: "application/json" },
        signal: AbortSignal.timeout(3500),
      },
    );
    if (!response.ok) return null;
    const { subscriber } = await response.json() as { subscriber?: {
      entitlements?: Record<string, { product_identifier?: string; expires_date?: string | null; grace_period_expires_date?: string | null }>;
      subscriptions?: Record<string, { is_sandbox?: boolean; refunded_at?: string | null; grace_period_expires_date?: string | null }>;
    } };
    const entitlements = subscriber?.entitlements;
    if (!entitlements || typeof entitlements !== "object" || Array.isArray(entitlements)) return null;
    for (const tier of ["pro", "plus"] as const) {
      const item = entitlements[tier];
      if (!item) continue;
      const receipt = item.product_identifier ? subscriber?.subscriptions?.[item.product_identifier] : undefined;
      if (!receipt || typeof receipt.is_sandbox !== "boolean") return null;
      if (receipt.is_sandbox !== (environment === "sandbox") || receipt.refunded_at) continue;
      let activeTier: "pro" | "plus" | null = null;
      if (item.expires_date === null) {
        activeTier = tier;
      } else {
        const expiry = Date.parse(item.expires_date ?? "");
        if (!Number.isFinite(expiry)) return null;
        if (expiry > nowMs) {
          activeTier = tier;
        } else {
          const graceEnd = item.grace_period_expires_date ?? receipt.grace_period_expires_date;
          if (graceEnd != null) {
            const grace = Date.parse(graceEnd);
            if (!Number.isFinite(grace)) return null;
            if (grace > nowMs) activeTier = tier;
          }
        }
      }
      if (activeTier) {
        if (activeTier === "pro") {
          shortNonProTierCache.delete(shortNonProCacheKey("v1", environment, params.userId));
        } else if (allowShortCache) {
          writeShortNonProTierCache("v1", environment, params.userId, activeTier, nowMs);
        }
        return activeTier;
      }
    }
    if (allowShortCache) {
      writeShortNonProTierCache("v1", environment, params.userId, "free", nowMs);
    }
    return "free";
  } catch {
    shortNonProTierCache.delete(shortNonProCacheKey("v1", environment, params.userId));
    return null;
  }
}

export interface EdgeQuotaGateHandle {
  readonly allowed: true;
  readonly reservationId?: string;
  readonly stub?: DurableObjectStub;
  readonly effectiveTier?: QuotaSubscriptionTier;
  readonly degradedReason?: QuotaDegradedReason;
}

export interface EdgeQuotaGateBlocked {
  readonly allowed: false;
  readonly response: Response;
  readonly degradedReason?: QuotaDegradedReason;
}

/**
 * Builds the canonical structured HTTP 402 / 429 / 403 JSON response consumed by the iOS client.
 * Always includes `code`, `message`, `required_tier`, `current_tier`, `retry_after_seconds` (for 429),
 * and `reset_at` (for quota caps), plus `X-ReaderPod-Quota-Degraded: missing_rc_secret` when
 * the credential for the selected billing authority is absent.
 */
export function buildQuotaErrorResponse(
  result: QuotaReservationResult,
  env?: QuotaLedgerEnv
): Response {
  if (result.code === "MEMBERSHIP_UNAVAILABLE") return quotaMembershipUnavailable(env);
  const isRateLimited = result.status === 429;
  const retryAfterSeconds = isRateLimited
    ? Math.max(1, Math.ceil(result.retryAfterSeconds ?? 60))
    : null;
  const code: QuotaBlockedErrorCode =
    result.code === "OK" || result.code === "ZERO_COST_BYPASS"
      ? isRateLimited
        ? "RATE_LIMITED"
        : "QUOTA_EXCEEDED"
      : result.code;

  const headers: Record<string, string> = {
    "Cache-Control": "no-store",
    "X-ReaderPod-Tier": result.effectiveTier,
  };
  if (retryAfterSeconds !== null) {
    headers["Retry-After"] = String(retryAfterSeconds);
  }
  const degradedReason = getQuotaDegradedReason(env);
  if (degradedReason) {
    headers[QUOTA_DEGRADED_HEADER] = degradedReason;
  }

  const body: QuotaBlockedErrorBody = {
    code,
    message: result.message || "Usage limit reached.",
    required_tier: result.requiredTier ?? null,
    current_tier: result.effectiveTier,
    tier: result.effectiveTier,
    retry_after_seconds: retryAfterSeconds,
    reset_at: result.resetAtIso ?? null,
    ...(result.reason ? { reason: result.reason } : {}),
    ...(result.used !== undefined ? { used: result.used } : {}),
    ...(result.limit !== undefined && result.limit !== null ? { limit: result.limit } : {}),
    ...(result.fallbackToStandard !== undefined
      ? { fallback_to_standard: result.fallbackToStandard }
      : {}),
  };

  return Response.json(body, { status: result.status, headers });
}

export function quotaMembershipUnavailable(env?: QuotaLedgerEnv): Response {
  const degradedReason = getQuotaDegradedReason(env);
  return Response.json({
    code: "MEMBERSHIP_UNAVAILABLE",
    message: "Membership could not be verified. Try again shortly.",
  }, { status: 503, headers: {
    "Cache-Control": "no-store",
    ...(degradedReason ? { [QUOTA_DEGRADED_HEADER]: degradedReason } : {}),
  } });
}

export async function enforceEdgeUserQuota(params: {
  env: QuotaLedgerEnv;
  userId?: string;
  clientIp?: string;
  trustedWorkerTierHeader?: string | null;
  skuId: string;
  capability: QuotaCapability;
  estimatedUnits: number;
  estimatedOutputUnits?: number;
  cacheHit?: boolean;
  articleKey?: string | null;
  estimatedAudioDurationMs?: number;
  skipCapabilityQuota?: boolean;
  revenueCatFetcher?: (url: string, init: RequestInit) => Promise<Response>;
  nowMs?: number;
}): Promise<EdgeQuotaGateHandle | EdgeQuotaGateBlocked> {
  const degradedReason = getQuotaDegradedReason(params.env);
  const isTtsCapability =
    params.capability === "tts_standard" || params.capability === "tts_frontier";
  // Non-TTS cache hits bypass DO metering completely (0 RevenueCat/DO calls on R2 hit).
  // TTS capabilities ALWAYS verify tier entitlement (Free cannot access Standard or Frontier AI voices,
  // Plus cannot access Frontier AI voices), while keeping R2 hits and entitled Standard voices at 0 cost.
  if (params.cacheHit && !isTtsCapability) {
    return degradedReason ? { allowed: true, degradedReason } : { allowed: true };
  }

  const ledgerKey = params.userId
    ? `user:${params.userId}`
    : `anon:${(params.clientIp || "unknown").trim()}`;
  const stub = resolveQuotaStub(params.env, ledgerKey);
  if (!stub) {
    if (revenueCatV2Enabled(params.env)) return { allowed: false, response: quotaMembershipUnavailable(params.env) };
    // When USER_QUOTA_LEDGER is unbound in legacy hermetic unit tests, fall back to stateless admission.
    return degradedReason ? { allowed: true, degradedReason } : { allowed: true };
  }

  const paidTier = await resolveAuthoritativePaidTier({
    env: params.env,
    stub,
    userId: params.userId,
    trustedWorkerTierHeader: params.trustedWorkerTierHeader,
    revenueCatFetcher: params.revenueCatFetcher,
    nowMs: params.nowMs,
  });

  const quotaLedgerUnavailable = (): EdgeQuotaGateBlocked => {
    if (paidTier === null) {
      return {
        allowed: false,
        ...(degradedReason ? { degradedReason } : {}),
        response: quotaMembershipUnavailable(params.env),
      };
    }
    const headers: Record<string, string> = { "Cache-Control": "no-store" };
    if (degradedReason) {
      headers[QUOTA_DEGRADED_HEADER] = degradedReason;
    }
    return {
      allowed: false,
      ...(degradedReason ? { degradedReason } : {}),
      response: Response.json(
        {
          code: "QUOTA_LEDGER_UNAVAILABLE",
          message: "Unable to verify account quota right now. Please try again.",
        },
        { status: 503, headers }
      ),
    };
  };

  const reservePath = paidTier === null ? EXISTING_TRIAL_RESERVE_PATH : "/reserve";
  let resp: Response;
  try {
    resp = await stub.fetch(`https://quota-do.internal${reservePath}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        skuId: params.skuId,
        capability: params.capability,
        estimatedUnits: params.estimatedUnits,
        estimatedOutputUnits: params.estimatedOutputUnits,
        cacheHit: Boolean(params.cacheHit),
        articleKey: params.articleKey,
        estimatedAudioDurationMs: params.estimatedAudioDurationMs,
        skipCapabilityQuota: params.skipCapabilityQuota,
        paidTier,
        isAuthenticated: Boolean(params.userId),
        nowMs: params.nowMs,
      } satisfies QuotaReservationRequest),
    });
  } catch {
    return quotaLedgerUnavailable();
  }

  if (!resp.ok) {
    await resp.body?.cancel().catch(() => undefined);
    return quotaLedgerUnavailable();
  }

  let result: QuotaReservationResult;
  try {
    result = (await resp.json()) as QuotaReservationResult;
  } catch {
    return quotaLedgerUnavailable();
  }
  if (!result.allowed) {
    return {
      allowed: false,
      ...(degradedReason ? { degradedReason } : {}),
      response: buildQuotaErrorResponse(result, params.env),
    };
  }

  return {
    allowed: true,
    reservationId: result.reservationId,
    stub,
    effectiveTier: result.effectiveTier,
    ...(degradedReason ? { degradedReason } : {}),
  };
}

/**
 * Enforces the daily MCP (OAuth) invocation cap (5/day on Free; unlimited on Trial / Plus / Pro).
 * Exported cleanly for both `/v1/mcp` and future MCP OAuth routes.
 */
export async function enforceEdgeMcpDailyQuota(params: {
  env: QuotaLedgerEnv;
  userId?: string;
  clientIp?: string;
  trustedWorkerTierHeader?: string | null;
  revenueCatFetcher?: (url: string, init: RequestInit) => Promise<Response>;
  nowMs?: number;
}): Promise<EdgeQuotaGateHandle | EdgeQuotaGateBlocked> {
  return enforceEdgeUserQuota({
    env: params.env,
    userId: params.userId,
    clientIp: params.clientIp,
    trustedWorkerTierHeader: params.trustedWorkerTierHeader,
    skuId: "mcp:invocation",
    capability: "mcp",
    estimatedUnits: 1,
    cacheHit: false,
    revenueCatFetcher: params.revenueCatFetcher,
    nowMs: params.nowMs,
  });
}

export async function reconcileEdgeUserQuota(
  handle: EdgeQuotaGateHandle,
  params: {
    succeeded: boolean;
    actualMicroUsd?: number;
    actualUnits?: number;
    actualAudioDurationMs?: number;
    nowMs?: number;
  }
): Promise<void> {
  if (!handle.stub || !handle.reservationId) return;
  try {
    const resp = await handle.stub.fetch("https://quota-do.internal/reconcile", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        reservationId: handle.reservationId,
        succeeded: params.succeeded,
        actualMicroUsd: params.actualMicroUsd,
        actualUnits: params.actualUnits,
        actualAudioDurationMs: params.actualAudioDurationMs,
        nowMs: params.nowMs,
      } satisfies QuotaReconcileRequest),
    });
    await resp.body?.cancel().catch(() => undefined);
  } catch {
    // Stale reservation auto-reclaims after 5 minutes if reconcile fails.
  }
}

export function formatMicroUsdAsUsd(microUsd: number): number {
  return Number((microUsd / MICROUSD_PER_USD).toFixed(6));
}
