import editorial from "../../backend/apps/discovery/editorial_topics.json" with { type: "json" };
/**
 * TypeSafe Jev (System One API) Edge Client for Discover V2 (Issue #11, ADR-0011).
 *
 * Routing priority (2026-12-09 native Cloudflare AI Gateway standard):
 *   1. Native Cloudflare Workers AI Binding (`env.AI.run`) routed through AI Gateway BYOK:
 *      `env.AI.run("typesafe/jev-1.14.0", { state, questions }, { gateway: { id: "readerpod-ai-gateway" } })`
 *      Automatically uses the native `TypeSafe AI` provider key stored under alias `default` in
 *      Cloudflare AI Gateway (ZERO duplicate Custom Provider required).
 *   2. Direct TypeSafe API fallback (local/test override when `env.AI` is absent):
 *      POST https://api.typesafe.ai/v1/systemone (`Authorization: Bearer <TYPESAFE_API_KEY>`)
 *
 * Non-negotiable invariants:
 * - Pricing baseline: $0.042 / 1M input tokens, $0 output tokens.
 * - Enforces a hard shared monthly budget cap (`JEV_MONTHLY_BUDGET_USD`, default $5.00/mo).
 * - Fails closed cleanly on missing binding/key, exhausted budget, 429, timeout, or upstream error —
 *   NEVER falls back to Gemini, OpenAI, Google Ranking API, or any other paid provider.
 * - Privacy guard: NEVER transmits `user_id`, email addresses, full reading history, or Zone B/C
 *   private content to TypeSafe.
 */

import {
  admitEdgeJevCall,
  MICROUSD_PER_USD,
  reconcileEdgeAdmission,
  type CostGuardEnv,
} from "./cost-budget-guard";
import { edgeAIGatewayMetadataFields, type EdgeAIGatewayTrigger } from "./ai/gateway-metadata";
import { sha256Hex } from "./r2-cache";

export const DEFAULT_JEV_BASE_URL = "https://api.typesafe.ai";
export const DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace";
export const DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway";
export const DEFAULT_JEV_MODEL = "jev-1.14.0";
export const JEV_INPUT_PRICE_PER_MILLION_USD = 0.042;
export const DEFAULT_JEV_MONTHLY_BUDGET_USD = 5.0;
export const DEFAULT_JEV_TIMEOUT_MS = 10_000;
export const JEV_ARTICLE_INTEL_VERSION = editorial.version;
export const JEV_RERANK_VERSION = "rerank_v2";
export const DEFAULT_JEV_ARTICLE_BATCH_SIZE = 10;
export const DEFAULT_JEV_BATCH_CONCURRENCY = 8;

export interface AiBindingLike {
  run: (
    model: string,
    inputs: Record<string, unknown>,
    options?: { gateway?: { id: string; metadata?: Record<string, string> } }
  ) => Promise<unknown>;
}

export interface JevEnv extends CostGuardEnv {
  AI?: AiBindingLike;
  CONTENT_BUCKET?: R2Bucket;
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
  CF_AIG_BYOK_ALIAS?: string;
  TYPESAFE_API_KEY?: string;
  JEV_MODEL?: string;
  JEV_BASE_URL?: string;
  JEV_MONTHLY_BUDGET_USD?: string;
  DISCOVER_JEV_PERSONALIZED_RERANK?: string;
}

export interface JevNoulQuestion {
  type: "noul";
  instructions: string;
  criteria?: { true?: string | null; false?: string | null };
}

export interface JevChoiceQuestion {
  type: "choice";
  instructions: string;
  criteria: Record<string, string | null>;
}

export interface JevScoreQuestion {
  type: "score";
  instructions: string;
  criteria: string[];
}

export type JevQuestion = JevNoulQuestion | JevChoiceQuestion | JevScoreQuestion;

export interface JevNoulAnswer {
  type: "noul";
  noul: number;
}

export interface JevChoiceAnswer {
  type: "choice";
  choice: string;
  confidence: number;
  probabilities: Record<string, number>;
}

export interface JevScoreAnswer {
  type: "score";
  score: number;
  confidence: number;
  legend: Record<string, string>;
  probabilities: Record<string, number>;
}

export type JevAnswer = JevNoulAnswer | JevChoiceAnswer | JevScoreAnswer;

export interface JevUsage {
  input_tokens: number;
  output_tokens: number;
}

export interface JevSystemOneResponse {
  model: string;
  answers: Record<string, JevAnswer>;
  usage: JevUsage;
}

export interface JevBudgetLedger {
  month: string;
  input_tokens: number;
  output_tokens: number;
  estimated_cost_usd: number;
  calls: number;
  updated_at: string;
  write_ids: string[];
}

export type JevRouteMode = "cloudflare_ai_binding" | "direct" | "unconfigured";

export interface JevCallOutcome {
  ok: boolean;
  routeMode: JevRouteMode;
  response?: JevSystemOneResponse;
  estimatedCostUsd: number;
  httpStatus?: number;
  errorDetail?: string;
  unavailableReason?:
    | "unconfigured"
    | "budget_exceeded"
    | "privacy_violation"
    | "rate_limited"
    | "overloaded"
    | "upstream_error"
    | "timeout";
}

export interface JevResolvedTransport {
  mode: JevRouteMode;
  gatewayId: string;
  endpoint: string;
  headers: Record<string, string>;
}

const FORBIDDEN_PRIVACY_KEYS = new Set([
  "user_id",
  "userId",
  "email",
  "full_reading_history",
  "private_body",
  "access_token",
]);

function containsForbiddenPrivacyField(value: unknown, depth = 0): boolean {
  if (depth > 5 || !value || typeof value !== "object") return false;
  if (Array.isArray(value)) {
    return value.some((item) => containsForbiddenPrivacyField(item, depth + 1));
  }
  for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
    if (FORBIDDEN_PRIVACY_KEYS.has(k)) return true;
    if (containsForbiddenPrivacyField(v, depth + 1)) return true;
  }
  return false;
}

export function resolveJevTransport(env?: JevEnv): JevResolvedTransport {
  const gatewayId = (
    env?.CF_AIG_GATEWAY_ID ||
    env?.CF_AI_GATEWAY_ID ||
    DEFAULT_CF_AIG_GATEWAY_ID
  ).trim();

  // 1. Primary production path: native Cloudflare Workers AI binding (`env.AI.run`) via AI Gateway
  if (env?.AI && typeof env.AI.run === "function") {
    return {
      mode: "cloudflare_ai_binding",
      gatewayId,
      endpoint: `cf-ai-binding://${gatewayId}/typesafe`,
      headers: {},
    };
  }

  // 2. Fallback direct TypeSafe API key (standalone dev / unit tests)
  const apiKey = (env?.TYPESAFE_API_KEY || "").trim();
  if (apiKey) {
    const base = (env?.JEV_BASE_URL || DEFAULT_JEV_BASE_URL).trim().replace(/\/+$/, "");
    return {
      mode: "direct",
      gatewayId,
      endpoint: `${base}/v1/systemone`,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        Authorization: `Bearer ${apiKey}`,
      },
    };
  }

  return { mode: "unconfigured", gatewayId, endpoint: "", headers: {} };
}

export function isJevConfigured(env?: JevEnv): boolean {
  return resolveJevTransport(env).mode !== "unconfigured";
}

export function estimateJevCostUsd(inputTokens: number): number {
  if (!Number.isFinite(inputTokens) || inputTokens <= 0) return 0;
  return Number(((inputTokens / 1_000_000) * JEV_INPUT_PRICE_PER_MILLION_USD).toFixed(8));
}

export function resolveJevBudgetCapUsd(env?: JevEnv): number {
  const parsed = Number.parseFloat((env?.JEV_MONTHLY_BUDGET_USD || "").trim());
  if (Number.isFinite(parsed) && parsed >= 0) {
    return parsed;
  }
  return DEFAULT_JEV_MONTHLY_BUDGET_USD;
}

function currentBudgetMonth(now: Date = new Date()): string {
  return now.toISOString().slice(0, 7);
}

function budgetLedgerKey(month: string): string {
  return `discover/jev-budget/v1/${month}.json`;
}

function emptyJevBudgetLedger(month: string, now: Date): JevBudgetLedger {
  return {
    month,
    input_tokens: 0,
    output_tokens: 0,
    estimated_cost_usd: 0,
    calls: 0,
    updated_at: now.toISOString(),
    write_ids: [],
  };
}

function normalizeJevBudgetLedger(
  parsed: Partial<JevBudgetLedger>,
  month: string,
  now: Date
): JevBudgetLedger {
  return {
    month,
    input_tokens: typeof parsed.input_tokens === "number" ? parsed.input_tokens : 0,
    output_tokens: typeof parsed.output_tokens === "number" ? parsed.output_tokens : 0,
    estimated_cost_usd:
      typeof parsed.estimated_cost_usd === "number" ? parsed.estimated_cost_usd : 0,
    calls: typeof parsed.calls === "number" ? parsed.calls : 0,
    updated_at: typeof parsed.updated_at === "string" ? parsed.updated_at : now.toISOString(),
    write_ids: Array.isArray(parsed.write_ids)
      ? parsed.write_ids.filter((id): id is string => typeof id === "string").slice(-5_000)
      : [],
  };
}

async function readJevBudgetLedgerObject(
  bucket: R2Bucket,
  month: string,
  now: Date
): Promise<{ object: R2ObjectBody | null; ledger: JevBudgetLedger }> {
  const object = await bucket.get(budgetLedgerKey(month));
  if (!object) return { object: null, ledger: emptyJevBudgetLedger(month, now) };
  const parsed = (await object.json().catch(() => null)) as Partial<JevBudgetLedger> | null;
  if (!parsed || typeof parsed !== "object") {
    throw new Error("jev_budget_ledger_corrupt");
  }
  return { object, ledger: normalizeJevBudgetLedger(parsed, month, now) };
}

interface CachedJevBudgetLedger {
  etag: string;
  version: string;
  size: number;
  ledger: JevBudgetLedger;
}

// Conditional-ETag cache keyed strictly to the live R2 version/etag so hot-path reads
// avoid re-downloading and re-parsing 195KB of write_ids when the ledger has not changed.
let jevBudgetLedgerCaches = new WeakMap<R2Bucket, Map<string, CachedJevBudgetLedger>>();

export function resetJevBudgetLedgerCacheForTests(): void {
  jevBudgetLedgerCaches = new WeakMap();
}

function invalidateJevBudgetLedgerCache(bucket: R2Bucket, month: string): void {
  jevBudgetLedgerCaches.get(bucket)?.delete(month);
}

export async function readJevBudgetLedger(
  env?: JevEnv,
  now: Date = new Date()
): Promise<JevBudgetLedger> {
  const month = currentBudgetMonth(now);
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return emptyJevBudgetLedger(month, now);
  const key = budgetLedgerKey(month);
  const bucketCache = jevBudgetLedgerCaches.get(bucket);
  const prior = bucketCache?.get(month);
  const object = prior
    ? await bucket.get(key, { onlyIf: { etagDoesNotMatch: prior.etag } })
    : await bucket.get(key);
  if (!object) {
    bucketCache?.delete(month);
    return emptyJevBudgetLedger(month, now);
  }
  if (!("json" in object)) {
    if (
      prior &&
      object.key === key &&
      object.version === prior.version &&
      object.etag === prior.etag &&
      object.size === prior.size
    ) {
      return { ...prior.ledger, write_ids: [...prior.ledger.write_ids] };
    }
    bucketCache?.delete(month);
    throw new Error("jev_budget_ledger_corrupt");
  }
  const parsed = (await object.json().catch(() => null)) as Partial<JevBudgetLedger> | null;
  if (!parsed || typeof parsed !== "object") {
    bucketCache?.delete(month);
    throw new Error("jev_budget_ledger_corrupt");
  }
  const ledger = normalizeJevBudgetLedger(parsed, month, now);
  if (object.key === key && object.etag && object.version && object.size > 0) {
    let cache = bucketCache;
    if (!cache) {
      cache = new Map();
      jevBudgetLedgerCaches.set(bucket, cache);
    }
    if (cache.size >= 4 && !cache.has(month)) {
      const oldest = cache.keys().next().value;
      if (oldest !== undefined) cache.delete(oldest);
    }
    cache.set(month, {
      etag: object.etag,
      version: object.version,
      size: object.size,
      ledger,
    });
  } else {
    bucketCache?.delete(month);
  }
  return { ...ledger, write_ids: [...ledger.write_ids] };
}

function budgetLedgerConditionalWriteOptions(object: R2ObjectBody | null): R2PutOptions {
  const etag = object?.etag || object?.httpEtag?.replace(/^W\//, "");
  return {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    // R2 is strongly consistent and conditional writes are atomic compare-and-swap primitives:
    // If-Match protects existing ledger updates and If-None-Match:* protects first creation.
    // Test doubles without ETags fall back to an unconditional write, matching the rest of the
    // worker test harness; production R2 always exposes an ETag.
    onlyIf: etag ? { etagMatches: etag } : object ? undefined : new Headers({ "if-none-match": "*" }),
  };
}

export async function recordJevUsageBatch(
  env: JevEnv | undefined,
  usages: JevUsage[],
  now: Date = new Date()
): Promise<number> {
  if (usages.length === 0) return 0;
  let totalInput = 0;
  let totalOutput = 0;
  let totalCost = 0;
  for (const usage of usages) {
    const inp = Math.max(0, usage.input_tokens || 0);
    const out = Math.max(0, usage.output_tokens || 0);
    totalInput += inp;
    totalOutput += out;
    totalCost += estimateJevCostUsd(inp);
  }
  totalCost = Number(totalCost.toFixed(8));
  if (!env?.CONTENT_BUCKET) return totalCost;

  const month = currentBudgetMonth(now);
  const key = budgetLedgerKey(month);
  const writeId = crypto.randomUUID();
  try {
    let lastStorageError: unknown = null;
    for (let attempt = 0; attempt < 5; attempt += 1) {
      try {
        const { object, ledger } = await readJevBudgetLedgerObject(env.CONTENT_BUCKET, month, now);
        // A lost acknowledgement can occur after R2 committed the prior conditional write.
        // The stable per-call write id makes retrying this exact mutation idempotent, while
        // independently identical batches still receive distinct ids and remain separate usage.
        if (ledger.write_ids.includes(writeId)) return totalCost;
        const updated: JevBudgetLedger = {
          month: ledger.month,
          input_tokens: ledger.input_tokens + totalInput,
          output_tokens: ledger.output_tokens + totalOutput,
          estimated_cost_usd: Number((ledger.estimated_cost_usd + totalCost).toFixed(8)),
          calls: ledger.calls + usages.length,
          updated_at: now.toISOString(),
          write_ids: [...ledger.write_ids, writeId].slice(-5_000),
        };
        const result = await env.CONTENT_BUCKET.put(
          key,
          JSON.stringify(updated),
          budgetLedgerConditionalWriteOptions(object)
        );
        // Conditional R2 writes return null only when another writer won the race. Re-read and retry;
        // persistent write failure throws so the caller cannot mistake an unrecorded paid call for
        // successful budget accounting.
        if (result !== null) {
          invalidateJevBudgetLedgerCache(env.CONTENT_BUCKET, month);
          return totalCost;
        }
      } catch (error) {
        if (isJevBudgetLedgerError(error)) throw error;
        lastStorageError = error;
        if (attempt < 4) {
          await new Promise((resolve) => setTimeout(resolve, Math.min(600, 75 * 2 ** attempt)));
        }
      }
    }
    if (lastStorageError) throw lastStorageError;
    throw new Error("jev_budget_ledger_cas_contention");
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (message.startsWith("jev_budget_ledger_")) throw error;
    throw new Error(`jev_budget_ledger_write_failed: ${message.slice(0, 200)}`);
  }
}

function isJevBudgetLedgerError(error: unknown): error is Error {
  return error instanceof Error && error.message.startsWith("jev_budget_ledger_");
}

async function recordJevUsage(
  env: JevEnv | undefined,
  usage: JevUsage,
  now: Date = new Date()
): Promise<number> {
  return recordJevUsageBatch(env, [usage], now);
}

function parseRetryAfterMs(headerVal: string | null): number {
  if (!headerVal) return 500;
  const numeric = Number(headerVal.trim());
  if (Number.isFinite(numeric) && numeric >= 0) {
    return Math.min(3_000, Math.round(numeric * 1000));
  }
  return 500;
}

function unwrapBindingResponse(raw: unknown): JevSystemOneResponse | null {
  if (!raw || typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  const candidate =
    obj.answers && typeof obj.answers === "object"
      ? obj
      : obj.result && typeof obj.result === "object"
        ? (obj.result as Record<string, unknown>)
        : null;
  if (!candidate || !candidate.answers || typeof candidate.answers !== "object") {
    return null;
  }
  const usageRaw = (candidate.usage || {}) as Record<string, unknown>;
  return {
    model: typeof candidate.model === "string" ? candidate.model : DEFAULT_JEV_MODEL,
    answers: candidate.answers as Record<string, JevAnswer>,
    usage: {
      input_tokens: typeof usageRaw.input_tokens === "number" ? usageRaw.input_tokens : 0,
      output_tokens: typeof usageRaw.output_tokens === "number" ? usageRaw.output_tokens : 0,
    },
  };
}

function meteredJevUsage(usage: JevUsage, estimatedInputTokens: number): JevUsage {
  if (usage.input_tokens > 0) return usage;
  return {
    input_tokens: Math.max(1, Math.round(estimatedInputTokens)),
    output_tokens: Math.max(0, usage.output_tokens || 0),
  };
}

export async function callJevSystemOne(
  env: JevEnv | undefined,
  state: string | Record<string, unknown> | unknown[],
  questions: Record<string, JevQuestion>,
  options?: {
    model?: string;
    timeoutMs?: number;
    maxRetries?: number;
    estimatedInputTokens?: number;
    now?: Date;
    preloadedLedger?: JevBudgetLedger;
    skipBudgetWrite?: boolean;
    action?: string;
    trigger?: EdgeAIGatewayTrigger;
  }
): Promise<JevCallOutcome> {
  const transport = resolveJevTransport(env);
  if (transport.mode === "unconfigured") {
    return {
      ok: false,
      routeMode: "unconfigured",
      estimatedCostUsd: 0,
      unavailableReason: "unconfigured",
    };
  }

  if (containsForbiddenPrivacyField(state)) {
    return {
      ok: false,
      routeMode: transport.mode,
      estimatedCostUsd: 0,
      unavailableReason: "privacy_violation",
    };
  }

  const now = options?.now ?? new Date();
  const capUsd = resolveJevBudgetCapUsd(env);
  const ledger = options?.preloadedLedger ?? (await readJevBudgetLedger(env, now));
  const estInputTokens = options?.estimatedInputTokens ?? 1_200;
  const projectedCost = estimateJevCostUsd(estInputTokens);
  if (ledger.estimated_cost_usd + projectedCost > capUsd) {
    return {
      ok: false,
      routeMode: transport.mode,
      estimatedCostUsd: 0,
      errorDetail: "budget_exceeded",
      unavailableReason: "budget_exceeded",
    };
  }
  const jevAdmission = admitEdgeJevCall(env, {
    estimatedInputTokens: estInputTokens,
    currentMonthSpendMicroUsd: Math.round(ledger.estimated_cost_usd * MICROUSD_PER_USD),
    monthlyCapMicroUsd: Math.round(capUsd * MICROUSD_PER_USD),
    nowMs: now.getTime(),
  });
  if (!jevAdmission.allowed) {
    return {
      ok: false,
      routeMode: transport.mode,
      estimatedCostUsd: 0,
      errorDetail: jevAdmission.reason ?? "budget_exceeded",
      unavailableReason: "budget_exceeded",
    };
  }

  const rawModel = (options?.model || env?.JEV_MODEL || DEFAULT_JEV_MODEL).trim();
  const maxRetries = Math.max(0, Math.min(2, options?.maxRetries ?? 1));
  let meteredInputTokens: number | null = null;

  try {
    // Native Cloudflare Workers AI Binding (`env.AI.run("typesafe/jev-1.14.0", { state, questions }, { gateway })`)
    if (transport.mode === "cloudflare_ai_binding" && env?.AI) {
      const bindingModel = rawModel.includes("/") ? rawModel : `typesafe/${rawModel}`;
      let lastErrorDetail = "binding_error";
      for (let attempt = 0; attempt <= maxRetries; attempt += 1) {
        try {
          const raw = await env.AI.run(
            bindingModel,
            { state, questions },
            {
              gateway: {
                id: transport.gatewayId,
                metadata: edgeAIGatewayMetadataFields(
                  options?.action || "discover:jev_system_one",
                  options?.trigger || "system_discover_jev"
                ),
              },
            }
          );
          const parsed = unwrapBindingResponse(raw);
          if (!parsed) {
            return {
              ok: false,
              routeMode: "cloudflare_ai_binding",
              estimatedCostUsd: 0,
              httpStatus: 502,
              errorDetail: "missing_answers_in_binding_response",
              unavailableReason: "upstream_error",
            };
          }
          const usage = meteredJevUsage(parsed.usage, estInputTokens);
          const cost = options?.skipBudgetWrite
            ? estimateJevCostUsd(usage.input_tokens)
            : await recordJevUsage(env, usage, now);
          meteredInputTokens = usage.input_tokens;
          return {
            ok: true,
            routeMode: "cloudflare_ai_binding",
            httpStatus: 200,
            response: { ...parsed, usage },
            estimatedCostUsd: cost,
          };
        } catch (err) {
          lastErrorDetail = err instanceof Error ? err.message.slice(0, 240) : String(err).slice(0, 240);
          if (isJevBudgetLedgerError(err)) {
            return {
              ok: false,
              routeMode: "cloudflare_ai_binding",
              estimatedCostUsd: 0,
              httpStatus: 502,
              errorDetail: lastErrorDetail,
              unavailableReason: "upstream_error",
            };
          }
          const lowerErr = lastErrorDetail.toLowerCase();
          const isRateLimit = lastErrorDetail.includes("429") || lowerErr.includes("rate limit");
          const isOverloaded = lastErrorDetail.includes("529") || lowerErr.includes("overloaded");
          if (isRateLimit || isOverloaded) {
            if (attempt < maxRetries) {
              await new Promise((resolve) => setTimeout(resolve, 600 * (attempt + 1)));
              continue;
            }
            return {
              ok: false,
              routeMode: "cloudflare_ai_binding",
              estimatedCostUsd: 0,
              httpStatus: isOverloaded ? 529 : 429,
              errorDetail: lastErrorDetail,
              unavailableReason: isOverloaded ? "overloaded" : "rate_limited",
            };
          }
          if (attempt < maxRetries) {
            await new Promise((resolve) => setTimeout(resolve, 350));
            continue;
          }
        }
      }
      return {
        ok: false,
        routeMode: "cloudflare_ai_binding",
        estimatedCostUsd: 0,
        httpStatus: 502,
        errorDetail: lastErrorDetail,
        unavailableReason: "upstream_error",
      };
    }

    // Direct TypeSafe HTTP fallback (standalone dev / tests)
    const model = rawModel.replace(/^typesafe\//, "");
    const timeoutMs = Math.max(500, Math.min(20_000, options?.timeoutMs ?? DEFAULT_JEV_TIMEOUT_MS));
    const payload = JSON.stringify({ model, state, questions });

    let lastReason: JevCallOutcome["unavailableReason"] = "upstream_error";
    let lastHttpStatus: number | undefined;
    let lastErrorDetail: string | undefined;

    for (let attempt = 0; attempt <= maxRetries; attempt += 1) {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), timeoutMs);
      try {
        const resp = await fetch(transport.endpoint, {
          method: "POST",
          signal: controller.signal,
          headers: transport.headers,
          body: payload,
        });
        lastHttpStatus = resp.status;

        if (resp.ok) {
          const data = (await resp.json()) as JevSystemOneResponse;
          if (!data || typeof data !== "object" || !data.answers || typeof data.answers !== "object") {
            return {
              ok: false,
              routeMode: transport.mode,
              estimatedCostUsd: 0,
              httpStatus: resp.status,
              unavailableReason: "upstream_error",
              errorDetail: "missing_answers_object",
            };
          }
          const usage = meteredJevUsage(
            {
              input_tokens: typeof data.usage?.input_tokens === "number" ? data.usage.input_tokens : 0,
              output_tokens: typeof data.usage?.output_tokens === "number" ? data.usage.output_tokens : 0,
            },
            estInputTokens
          );
          const cost = options?.skipBudgetWrite
            ? estimateJevCostUsd(usage.input_tokens)
            : await recordJevUsage(env, usage, now);
          meteredInputTokens = usage.input_tokens;
          return {
            ok: true,
            routeMode: transport.mode,
            httpStatus: resp.status,
            response: {
              model: data.model || model,
              answers: data.answers,
              usage,
            },
            estimatedCostUsd: cost,
          };
        }

        const rawErr = await resp.text().catch(() => "");
        lastErrorDetail = rawErr.slice(0, 240);

        if (resp.status === 429 || resp.status === 529) {
          const isOverloaded = resp.status === 529;
          lastReason = isOverloaded ? "overloaded" : "rate_limited";
          if (attempt < maxRetries) {
            const retryAfter = resp.headers.get("Retry-After");
            const delayMs = retryAfter
              ? parseRetryAfterMs(retryAfter)
              : Math.min(3_000, 600 * (attempt + 1));
            await new Promise((resolve) => setTimeout(resolve, delayMs));
            continue;
          }
          return {
            ok: false,
            routeMode: transport.mode,
            estimatedCostUsd: 0,
            httpStatus: resp.status,
            errorDetail: lastErrorDetail,
            unavailableReason: lastReason,
          };
        }

        if (resp.status >= 500 && attempt < maxRetries) {
          lastReason = "upstream_error";
          await new Promise((resolve) => setTimeout(resolve, 400 * (attempt + 1)));
          continue;
        }
        return {
          ok: false,
          routeMode: transport.mode,
          estimatedCostUsd: 0,
          httpStatus: resp.status,
          errorDetail: lastErrorDetail,
          unavailableReason: "upstream_error",
        };
      } catch (err) {
        if (isJevBudgetLedgerError(err)) {
          clearTimeout(timer);
          return {
            ok: false,
            routeMode: transport.mode,
            estimatedCostUsd: 0,
            httpStatus: lastHttpStatus,
            errorDetail: err.message.slice(0, 240),
            unavailableReason: "upstream_error",
          };
        }
        const isTimeout =
          err instanceof Error && (err.name === "AbortError" || err.name === "TimeoutError");
        lastReason = isTimeout ? "timeout" : "upstream_error";
        lastErrorDetail = err instanceof Error ? err.message.slice(0, 200) : "fetch_error";
        if (attempt < maxRetries) {
          await new Promise((resolve) => setTimeout(resolve, 350));
          continue;
        }
      } finally {
        clearTimeout(timer);
      }
    }

    return {
      ok: false,
      routeMode: transport.mode,
      estimatedCostUsd: 0,
      httpStatus: lastHttpStatus,
      errorDetail: lastErrorDetail,
      unavailableReason: lastReason,
    };
  } finally {
    if (meteredInputTokens !== null) {
      reconcileEdgeAdmission(jevAdmission.handle, {
        actualUnits: meteredInputTokens,
        succeeded: true,
        reason: "jev_system_one_ok",
        nowMs: now.getTime(),
      });
    } else {
      reconcileEdgeAdmission(jevAdmission.handle, {
        succeeded: false,
        cancelled: true,
        reason: "jev_system_one_failed",
        nowMs: now.getTime(),
      });
    }
  }
}

export interface JevArticleIntelInput {
  title: string;
  summary: string;
  source_name: string;
  source_domain: string;
  content_kind?: string;
}

export type JevTriageAction =
  | "pass"
  | "downrank"
  | "suppress_from_discover"
  | "uncertain"
  | "unassessed";

export type JevContentFormat =
  | "standalone_essay_or_report"
  | "podcast_episode"
  | "community_open_thread_or_ama"
  | "classifieds_or_job_board"
  | "housekeeping_or_announcement"
  | "link_roundup_or_stub"
  | "promotional_or_ad";

export type JevTimelinessType = "breaking_news" | "timely_discussion" | "evergreen_deep";

export const NON_STANDALONE_JEV_FORMATS: ReadonlySet<JevContentFormat> = new Set<JevContentFormat>([
  "community_open_thread_or_ama",
  "classifieds_or_job_board",
  "housekeeping_or_announcement",
  "link_roundup_or_stub",
  "promotional_or_ad",
]);

export interface JevArticleIntelDecision {
  ok: boolean;
  routeMode: JevRouteMode;
  intelVersion: string;
  contentFormat?: JevContentFormat;
  standaloneProbability?: number;
  timelinessType?: JevTimelinessType;
  primaryTopic?: string;
  secondaryTopics: string[];
  compositeScore?: number;
  triageAction: JevTriageAction;
  inputTokens: number;
  outputTokens: number;
  estimatedCostUsd: number;
  httpStatus?: number;
  errorDetail?: string;
  evidenceLevel?: "metadata_only" | "excerpt";
  evidenceHash?: string;
  answers?: Record<string, JevAnswer>;
  requestCorrelationId?: string;
  modelId?: string;
}


function canonicalEvidenceStateJson(state: Record<string, unknown>): string {
  return JSON.stringify(
    Object.fromEntries(
      Object.entries(state).sort(([left], [right]) => left.localeCompare(right))
    )
  );
}

async function evidenceStateHash(state: Record<string, unknown>): Promise<string> {
  return sha256Hex(canonicalEvidenceStateJson(state));
}

// Keep the catalog fingerprint tied to the exact bounded inputs sent to Jev.
// Individual classifications have historically used wider fields than batches.
function articleEvidence(item: JevArticleIntelInput, batch: boolean) {
  const summary = (item.summary || "").trim();
  const evidenceLevel = summary.length >= 40 ? "excerpt" as const : "metadata_only" as const;
  return {
    title: item.title.slice(0, batch ? 240 : 280),
    source: item.source_name.slice(0, batch ? 100 : 120),
    domain: item.source_domain.slice(0, batch ? 100 : 120),
    content_kind: item.content_kind || "article",
    evidence_level: evidenceLevel,
    ...(evidenceLevel === "excerpt" ? { excerpt: summary.slice(0, batch ? 420 : 650) } : {}),
  };
}

export async function matchesCatalogJevEvidence(
  item: JevArticleIntelInput,
  assessment: { jev_evidence_level?: string | null; jev_evidence_hash?: string | null },
) {
  if (!assessment.jev_evidence_hash || !item.title?.trim() || !item.source_name?.trim() || !item.source_domain?.trim()) return false;
  const evidence = articleEvidence(item, true);
  return assessment.jev_evidence_level === evidence.evidence_level &&
    assessment.jev_evidence_hash === await evidenceStateHash(evidence);
}

export const JEV_CONTENT_FORMAT_CRITERIA: Record<JevContentFormat, string> = {
  standalone_essay_or_report:
    "A self-contained essay, news report, investigative feature, technical guide, interview, or opinion piece whose value is in the text itself.",
  podcast_episode: "An audio podcast episode or recorded show entry.",
  community_open_thread_or_ama:
    "An open thread, hidden open thread, AMA, subscriber chat, or reader discussion prompt whose main value lives in a comments section.",
  classifieds_or_job_board:
    "A classifieds post, job board, hiring advertisement, or open-roles listing.",
  housekeeping_or_announcement:
    "Newsletter housekeeping, meetup schedule, contest voting prompt, reader survey, or site meta-update without a standalone essay.",
  link_roundup_or_stub:
    "A short list of assorted external links, bare software version tag release note, or teaser stub missing the main content.",
  promotional_or_ad:
    "Advertising copy, product sales pitch, affiliate listicle, or sponsored landing page.",
};

export const JEV_TIMELINESS_CRITERIA: Record<JevTimelinessType, string> = {
  breaking_news: "Time-sensitive news item whose relevance decays within 24-48 hours.",
  timely_discussion: "Tied to current industry/cultural developments relevant for days to weeks.",
  evergreen_deep: "Enduring concepts, history, science, tutorials, or essays valuable months or years later.",
};

export const JEV_DISCOVER_TOPIC_CRITERIA: Record<string, string> = Object.fromEntries(
  editorial.topics.map(({ id, criteria }) => [id, criteria])
);

/**
 * Centralized TypeSafe Jev Article Intelligence v2 question definitions.
 * Follows TypeSafe System One craft: one atomic judgment per question, concrete `false` criteria,
 * explicit `content_format` taxonomy + `is_standalone_reading` Noul so comment-dependent threads,
 * AMAs, classifieds, housekeeping notices, and link stubs are cleanly separated from real essays.
 *
 * When `subjectRef` is provided (e.g. `` "`articles.a0`" ``), every question points directly to
 * that named field so up to 10 articles can be audited in a single batched System One request.
 */
export function buildDiscoverArticleIntelQuestions(
  subjectRef: string = "this item"
): Record<string, JevQuestion> {
  return {
    content_format: {
      type: "choice",
      instructions: `Which content format best describes ${subjectRef}?`,
      criteria: JEV_CONTENT_FORMAT_CRITERIA,
    },
    is_standalone_reading: {
      type: "noul",
      instructions: `Is ${subjectRef} a self-contained article, essay, report, guide, or podcast episode that delivers reading value without needing a comments section?`,
      criteria: {
        true: "Self-contained essay, journalism, technical guide, interview, opinion column, or podcast episode whose substance is in the piece itself — even if brief or mentioning external links.",
        false:
          "Comment-dependent open thread, AMA, community discussion prompt, classifieds or job board, newsletter housekeeping/meetup/voting notice, bare link roundup, or teaser stub whose content is missing or lives in comments.",
      },
    },
    is_promotional_dominant: {
      type: "noul",
      instructions: `Is the primary purpose of ${subjectRef} advertising, sales copy, or affiliate promotion rather than informing the reader?`,
      criteria: {
        true: "Primarily a product pitch, affiliate listicle, SEO landing page, or ad disguised as an article.",
        false:
          "Primarily informative reporting, essay, tutorial, opinion, or podcast — even if sponsored or linking to the author's own work.",
      },
    },
    is_seo_filler_or_repetitive: {
      type: "noul",
      instructions: `Does ${subjectRef} read like hollow SEO filler or repetitive clickbait with negligible substance?`,
      criteria: {
        true: "Generic truisms, clickbait teasing, or keyword padding lacking concrete facts or argument.",
        false: "Communicates concrete news, technical guide, clear opinion, or structured analysis.",
      },
    },
    has_substantive_information: {
      type: "noul",
      instructions: `Does ${subjectRef} provide concrete facts, original reporting, technical explanation, or reasoned argument?`,
      criteria: {
        true: "Contains specific facts, data, technical depth, original reporting, or a clear thesis.",
        false:
          "Contains only vague teasing, community chat prompts, bare links, or boilerplate with no real takeaway.",
      },
    },
    fits_canonical_topic: {
      type: "noul",
      instructions: `Does ${subjectRef} clearly belong to one of ReaderPod's editorial reading topics?`,
      criteria: {
        true: "Clearly fits one or more canonical editorial topics.",
        false:
          "Outside editorial scope (such as general housekeeping, open-ended community chatter, or advertising) or too vague to categorize.",
      },
    },
    primary_topic: {
      type: "choice",
      instructions: `Which single canonical topic best describes ${subjectRef}?`,
      criteria: JEV_DISCOVER_TOPIC_CRITERIA,
    },
    timeliness_type: {
      type: "choice",
      instructions: `How quickly does the value of ${subjectRef} decay over time?`,
      criteria: JEV_TIMELINESS_CRITERIA,
    },
    substantive_depth_score: {
      type: "score",
      instructions: `Rate the analytical depth and standalone reading value evidenced in ${subjectRef}.`,
      criteria: [
        "Community open thread, classifieds or job ad, housekeeping notice, promotional shell, or empty stub with no standalone reading value.",
        "Brief update, link roundup, or light overview with limited supporting detail.",
        "Solid reporting, clear technical guide, or structured analysis with concrete evidence.",
        "Deep original investigation, technical synthesis, or enduring long-form essay.",
      ],
    },
  };
}

/**
 * Pure deterministic truth table mapping Jev System One probabilities to Discover triage + score.
 * Keeps calibrated thresholds (`0.7 / 0.3` Noul bands) visible and unit-testable in code.
 */
export function evaluateDiscoverArticleJevAnswers(
  ans: Record<string, JevAnswer>,
  options: { hasSummary: boolean }
): {
  contentFormat?: JevContentFormat;
  standaloneProbability: number;
  timelinessType?: JevTimelinessType;
  primaryTopic?: string;
  secondaryTopics: string[];
  compositeScore: number;
  triageAction: Exclude<JevTriageAction, "unassessed">;
} {
  const hasSummary = options.hasSummary;
  const pPromo = ans.is_promotional_dominant?.type === "noul" ? ans.is_promotional_dominant.noul : 0;
  const pSeo =
    ans.is_seo_filler_or_repetitive?.type === "noul" ? ans.is_seo_filler_or_repetitive.noul : 0;
  const pSub =
    ans.has_substantive_information?.type === "noul" ? ans.has_substantive_information.noul : 0.5;
  const pStandalone =
    ans.is_standalone_reading?.type === "noul" ? ans.is_standalone_reading.noul : 0.5;
  const pFits = ans.fits_canonical_topic?.type === "noul" ? ans.fits_canonical_topic.noul : 0.5;

  let depthRaw = 1.5;
  let zeroDepthProb = 0;
  if (ans.substantive_depth_score?.type === "score") {
    depthRaw = Math.max(0, Math.min(3, ans.substantive_depth_score.score));
    zeroDepthProb = ans.substantive_depth_score.probabilities?.["0"] ?? 0;
    // Guard against two-peaked score means masking level-0 dominance (TypeSafe SKILL.md)
    if (zeroDepthProb >= 0.65) {
      depthRaw = Math.min(depthRaw, 0.5);
    }
  }

  let contentFormat: JevContentFormat | undefined;
  let pFormat = 0;
  if (ans.content_format?.type === "choice") {
    const chosen = ans.content_format.choice as JevContentFormat;
    if (chosen in JEV_CONTENT_FORMAT_CRITERIA) {
      contentFormat = chosen;
      pFormat =
        ans.content_format.probabilities?.[chosen] ?? ans.content_format.confidence ?? 0;
    }
  }

  let timelinessType: JevTimelinessType | undefined;
  if (ans.timeliness_type?.type === "choice" && ans.timeliness_type.choice in JEV_TIMELINESS_CRITERIA) {
    timelinessType = ans.timeliness_type.choice as JevTimelinessType;
  }

  let primaryTopic: string | undefined;
  const secondaryTopics: string[] = [];
  if (pFits >= 0.55 && ans.primary_topic?.type === "choice") {
    const winner = ans.primary_topic.choice;
    if (Object.hasOwn(JEV_DISCOVER_TOPIC_CRITERIA, winner)) {
      primaryTopic = winner;
      for (const [k, prob] of Object.entries(ans.primary_topic.probabilities || {}).sort(
        (a, b) => b[1] - a[1]
      )) {
        if (
          k !== winner &&
          Object.hasOwn(JEV_DISCOVER_TOPIC_CRITERIA, k) &&
          prob >= 0.22 &&
          secondaryTopics.length < 2
        ) {
          secondaryTopics.push(k);
        }
      }
    }
  }

  const isNonStandaloneFormat =
    contentFormat !== undefined && NON_STANDALONE_JEV_FORMATS.has(contentFormat);
  const rawComposite =
    (depthRaw / 3) * 0.35 +
    pStandalone * 0.25 +
    pSub * 0.2 +
    (1 - pPromo) * 0.1 +
    (1 - pSeo) * 0.1;
  const formatPenalty = isNonStandaloneFormat ? 0.35 : 0;
  const compositeScore = Number(
    Math.max(0, Math.min(1, rawComposite - formatPenalty)).toFixed(4)
  );

  // Calibrated 0.7 / 0.3 truth table:
  // 1. Non-standalone community threads, AMAs, classifieds, housekeeping, and link stubs are
  //    suppressed decisively even on metadata_only when the title/format itself is unambiguous.
  // 2. Promotional/SEO slop suppresses with excerpt evidence (and downranks on metadata_only).
  const strongNonStandalone =
    (isNonStandaloneFormat && pFormat >= 0.65 && pStandalone <= 0.35) ||
    (pStandalone <= 0.28 && (hasSummary || isNonStandaloneFormat));
  const highSlop = (pPromo >= 0.72 || pSeo >= 0.72) && pSub <= 0.35;

  let triageAction: Exclude<JevTriageAction, "unassessed"> = "pass";
  if (strongNonStandalone) {
    triageAction = "suppress_from_discover";
  } else if (highSlop && hasSummary) {
    triageAction = "suppress_from_discover";
  } else if (
    isNonStandaloneFormat ||
    pStandalone < 0.45 ||
    highSlop ||
    pPromo >= 0.6 ||
    pSeo >= 0.6 ||
    (hasSummary && pSub <= 0.3) ||
    zeroDepthProb >= 0.7
  ) {
    triageAction = "downrank";
  } else if (
    pStandalone < 0.65 ||
    (pSub >= 0.35 && pSub <= 0.65 && (pPromo >= 0.45 || pSeo >= 0.45))
  ) {
    triageAction = "uncertain";
  }

  return {
    contentFormat,
    standaloneProbability: Number(pStandalone.toFixed(4)),
    timelinessType,
    primaryTopic,
    secondaryTopics,
    compositeScore,
    triageAction,
  };
}

/**
 * Single-pass bundled Jev Article Intelligence v2 (content format + standalone reading +
 * anti-slop + topic + depth score).
 * API failures NEVER return `"pass"` — they return `ok: false, triageAction: "unassessed"`.
 */
export async function classifyDiscoverArticleWithJev(
  env: JevEnv | undefined,
  item: JevArticleIntelInput,
  options?: {
    preloadedLedger?: JevBudgetLedger;
    skipBudgetWrite?: boolean;
  }
): Promise<JevArticleIntelDecision> {
  const evidenceState = articleEvidence(item, false);
  const evidenceLevel = evidenceState.evidence_level;
  const hasSummary = evidenceLevel === "excerpt";
  const requestCorrelationId = crypto.randomUUID();
  const outcome = await callJevSystemOne(
    env,
    evidenceState,
    buildDiscoverArticleIntelQuestions(),
    {
      timeoutMs: 8_000,
      maxRetries: 1,
      estimatedInputTokens: 1_600,
      preloadedLedger: options?.preloadedLedger,
      skipBudgetWrite: options?.skipBudgetWrite,
      action: "discover:jev_article_intel",
    }
  );

  if (!outcome.ok || !outcome.response) {
    return {
      ok: false,
      routeMode: outcome.routeMode,
      intelVersion: JEV_ARTICLE_INTEL_VERSION,
      secondaryTopics: [],
      triageAction: "unassessed",
      inputTokens: 0,
      outputTokens: 0,
      estimatedCostUsd: 0,
      httpStatus: outcome.httpStatus,
      errorDetail: outcome.errorDetail || outcome.unavailableReason,
    };
  }

  const evaluated = evaluateDiscoverArticleJevAnswers(outcome.response.answers, { hasSummary });

  return {
    ok: true,
    routeMode: outcome.routeMode,
    intelVersion: JEV_ARTICLE_INTEL_VERSION,
    contentFormat: evaluated.contentFormat,
    standaloneProbability: evaluated.standaloneProbability,
    timelinessType: evaluated.timelinessType,
    primaryTopic: evaluated.primaryTopic,
    secondaryTopics: evaluated.secondaryTopics,
    compositeScore: evaluated.compositeScore,
    triageAction: evaluated.triageAction,
    inputTokens: outcome.response.usage.input_tokens,
    outputTokens: outcome.response.usage.output_tokens,
    estimatedCostUsd: outcome.estimatedCostUsd,
    httpStatus: outcome.httpStatus,
    evidenceLevel,
    evidenceHash: await evidenceStateHash(evidenceState),
    answers: outcome.response.answers,
    requestCorrelationId,
    modelId: outcome.response.model,
  };
}

export interface JevArticleBatchResult {
  decisions: JevArticleIntelDecision[];
  requestCount: number;
  enrichedCount: number;
  batchUsages: JevUsage[];
  totalCostUsd: number;
  lastError: string | null;
}

const ARTICLE_INTEL_QUESTION_KEYS = [
  "content_format",
  "is_standalone_reading",
  "is_promotional_dominant",
  "is_seo_filler_or_repetitive",
  "has_substantive_information",
  "fits_canonical_topic",
  "primary_topic",
  "timeliness_type",
  "substantive_depth_score",
] as const;

/**
 * Multi-item batched Jev Article Intelligence v2 (`cookbooks/parallel_questions.md`,
 * `demos/content-audit.md`, `demos/airbnb-listing-search.md`).
 *
 * Packs up to 10 articles per single Jev System One call (`state.articles.a0..a9`, ~15K tokens —
 * well within Jev 1.14's 64k/32k context window) and runs chunks in parallel waves of up to 8 so
 * an entire 700+ item Discover catalog can be 100% audited in ~75 subrequests / ~2-3s / ~$0.026.
 *
 * Failed chunks return `ok: false, triageAction: "unassessed"` per item (NEVER silently `"pass"`).
 */
export async function classifyDiscoverArticleBatchWithJev(
  env: JevEnv | undefined,
  items: JevArticleIntelInput[],
  options?: {
    batchSize?: number;
    concurrency?: number;
    preloadedLedger?: JevBudgetLedger;
    skipBudgetWrite?: boolean;
  }
): Promise<JevArticleBatchResult> {
  const routeMode = resolveJevTransport(env).mode;
  if (items.length === 0) {
    return {
      decisions: [],
      requestCount: 0,
      enrichedCount: 0,
      batchUsages: [],
      totalCostUsd: 0,
      lastError: null,
    };
  }

  const batchSize = Math.max(1, Math.min(10, options?.batchSize ?? DEFAULT_JEV_ARTICLE_BATCH_SIZE));
  const concurrency = Math.max(
    1,
    Math.min(12, options?.concurrency ?? DEFAULT_JEV_BATCH_CONCURRENCY)
  );
  const preloadedLedger = options?.preloadedLedger ?? (await readJevBudgetLedger(env));
  const capUsd = resolveJevBudgetCapUsd(env);

  const makeUnassessed = (
    httpStatus?: number,
    errorDetail?: string
  ): JevArticleIntelDecision => ({
    ok: false,
    routeMode,
    intelVersion: JEV_ARTICLE_INTEL_VERSION,
    secondaryTopics: [],
    triageAction: "unassessed",
    inputTokens: 0,
    outputTokens: 0,
    estimatedCostUsd: 0,
    httpStatus,
    errorDetail,
  });

  const decisions: JevArticleIntelDecision[] = items.map(() => makeUnassessed(undefined, "skipped"));
  const chunks: Array<{ startIdx: number; slice: JevArticleIntelInput[] }> = [];
  for (let start = 0; start < items.length; start += batchSize) {
    chunks.push({ startIdx: start, slice: items.slice(start, start + batchSize) });
  }

  let requestCount = 0;
  let enrichedCount = 0;
  let totalCostUsd = 0;
  let lastError: string | null = null;
  const batchUsages: JevUsage[] = [];

  for (let waveStart = 0; waveStart < chunks.length; waveStart += concurrency) {
    const wave = chunks.slice(waveStart, waveStart + concurrency);
    // Stop cleanly before starting a wave if the shared monthly budget cap cannot cover the
    // whole concurrent wave. Individual calls in the wave share one mutable in-memory ledger,
    // so checking only one arbitrary chunk would undercount concurrent admissions.
    const waveProjectedCostUsd = wave.reduce(
      (sum, chunk) => sum + estimateJevCostUsd(400 + chunk.slice.length * 1_500),
      0
    );
    if (preloadedLedger.estimated_cost_usd + waveProjectedCostUsd > capUsd) {
      lastError = "http_0:budget_exceeded";
      for (let k = waveStart; k < chunks.length; k += 1) {
        const ch = chunks[k];
        for (let idx = 0; idx < ch.slice.length; idx += 1) {
          decisions[ch.startIdx + idx] = makeUnassessed(undefined, "budget_exceeded");
        }
      }
      break;
    }

    const waveOutcomes = await Promise.all(
      wave.map(async (chunk) => {
        const articlesState: Record<string, Record<string, unknown>> = {};
        const questions: Record<string, JevQuestion> = {};
        const hasSummaryFlags: boolean[] = [];

        for (let i = 0; i < chunk.slice.length; i += 1) {
          const item = chunk.slice[i];
          const key = `a${i}`;
          const evidence = articleEvidence(item, true);
          hasSummaryFlags.push(evidence.evidence_level === "excerpt");
          articlesState[key] = evidence;
          const perItemQuestions = buildDiscoverArticleIntelQuestions(`\`articles.${key}\``);
          for (const qKey of ARTICLE_INTEL_QUESTION_KEYS) {
            questions[`${key}_${qKey}`] = perItemQuestions[qKey];
          }
        }

        const estimatedInputTokens = 400 + chunk.slice.length * 1_500;
        const requestCorrelationId = crypto.randomUUID();
        const outcome = await callJevSystemOne(
          env,
          { articles: articlesState },
          questions,
          {
            timeoutMs: 12_000,
            maxRetries: 1,
            estimatedInputTokens,
            preloadedLedger,
            skipBudgetWrite: true,
            action: "discover:jev_article_intel_batch",
          }
        );
        return { chunk, hasSummaryFlags, outcome, requestCorrelationId, articlesState };
      })
    );

    let waveAllHardFailed = true;
    for (const { chunk, hasSummaryFlags, outcome, requestCorrelationId, articlesState } of waveOutcomes) {
      requestCount += 1;
      if (!outcome.ok || !outcome.response) {
        const errCode = `http_${outcome.httpStatus ?? 0}:${outcome.errorDetail || outcome.unavailableReason || "unavailable"}`;
        lastError = errCode;
        for (let i = 0; i < chunk.slice.length; i += 1) {
          decisions[chunk.startIdx + i] = makeUnassessed(
            outcome.httpStatus,
            outcome.errorDetail || outcome.unavailableReason
          );
        }
        continue;
      }

      waveAllHardFailed = false;
      batchUsages.push(outcome.response.usage);
      totalCostUsd = Number((totalCostUsd + outcome.estimatedCostUsd).toFixed(8));
      preloadedLedger.estimated_cost_usd = Number(
        (preloadedLedger.estimated_cost_usd + outcome.estimatedCostUsd).toFixed(8)
      );

      const perItemInputTokens = Math.round(
        outcome.response.usage.input_tokens / Math.max(1, chunk.slice.length)
      );
      const perItemOutputTokens = Math.round(
        outcome.response.usage.output_tokens / Math.max(1, chunk.slice.length)
      );
      const perItemCost = Number(
        (outcome.estimatedCostUsd / Math.max(1, chunk.slice.length)).toFixed(8)
      );

      const rawAnswers = outcome.response.answers;
      for (let i = 0; i < chunk.slice.length; i += 1) {
        const key = `a${i}`;
        const itemAnswers: Record<string, JevAnswer> = {};
        let foundAllAnswers = true;
        for (const qKey of ARTICLE_INTEL_QUESTION_KEYS) {
          const ans = rawAnswers[`${key}_${qKey}`];
          if (ans) {
            itemAnswers[qKey] = ans;
          } else {
            foundAllAnswers = false;
          }
        }
        if (!foundAllAnswers) {
          decisions[chunk.startIdx + i] = makeUnassessed(
            outcome.httpStatus,
            "missing_item_answers_in_batch"
          );
          continue;
        }
        const evaluated = evaluateDiscoverArticleJevAnswers(itemAnswers, {
          hasSummary: hasSummaryFlags[i],
        });
        enrichedCount += 1;
        decisions[chunk.startIdx + i] = {
          ok: true,
          routeMode: outcome.routeMode,
          intelVersion: JEV_ARTICLE_INTEL_VERSION,
          contentFormat: evaluated.contentFormat,
          standaloneProbability: evaluated.standaloneProbability,
          timelinessType: evaluated.timelinessType,
          primaryTopic: evaluated.primaryTopic,
          secondaryTopics: evaluated.secondaryTopics,
          compositeScore: evaluated.compositeScore,
          triageAction: evaluated.triageAction,
          inputTokens: perItemInputTokens,
          outputTokens: perItemOutputTokens,
          estimatedCostUsd: perItemCost,
          httpStatus: outcome.httpStatus,
          evidenceLevel: hasSummaryFlags[i] ? "excerpt" : "metadata_only",
          evidenceHash: await evidenceStateHash(articlesState[key]),
          answers: itemAnswers,
          requestCorrelationId,
          modelId: outcome.response.model,
        };
      }
    }

    // Abort remaining waves only if EVERY request in this wave failed (e.g. outage / auth / budget)
    if (waveAllHardFailed) {
      for (let k = waveStart + concurrency; k < chunks.length; k += 1) {
        const ch = chunks[k];
        for (let idx = 0; idx < ch.slice.length; idx += 1) {
          decisions[ch.startIdx + idx] = makeUnassessed(undefined, lastError || "wave_failed");
        }
      }
      break;
    }
  }

  if (batchUsages.length > 0 && !options?.skipBudgetWrite) {
    await recordJevUsageBatch(env, batchUsages);
  }

  return {
    decisions,
    requestCount,
    enrichedCount,
    batchUsages,
    totalCostUsd,
    lastError,
  };
}

export interface JevRerankItemInput {
  id: string;
  canonical_url?: string;
  title: string;
  summary: string;
  source_name: string;
  topics: string[];
  jev_assessed?: boolean;
  jev_composite_score?: number | null;
}

export interface JevRerankResult<T extends JevRerankItemInput> {
  ordered: T[];
  scores?: Map<string, number>;
  rejectedIds?: Set<string>;
  usedJev: boolean;
  reason?: string;
}

/**
 * Selective personalized reranking via TypeSafe Jev (disabled unless explicitly opted in via
 * `DISCOVER_JEV_PERSONALIZED_RERANK=true` and native `env.AI` binding or `TYPESAFE_API_KEY` + budget allow).
 *
 * Follows TypeSafe parallel-questions + rerank craft (`cookbooks/parallel_questions.md`,
 * `cookbooks/rerank_typesafe.md`, `demos/airbnb-listing-search.md`):
 * - Packs the entire shortlist (`c0..cN`) into ONE single System One request (8x fewer subrequests).
 * - Asks strictly atomic `Noul` questions per candidate (`rel_c{i}` for topic relevance, plus
 *   speculative `standalone_c{i}` for unassessed items) and combines probabilities in code.
 * - Filters out items Jev flags as non-standalone (`standalone_c{i} <= 0.30`) rather than boosting them.
 * - Receives ONLY anonymized topic preferences — NEVER user IDs or private history.
 */
export async function rerankCandidatesWithJev<T extends JevRerankItemInput>(
  env: JevEnv | undefined,
  preferredTopics: string[],
  candidates: T[],
  maxCandidates: number = 10,
  ctx?: ExecutionContext,
  options?: { preloadedLedgerPromise?: Promise<JevBudgetLedger> | null }
): Promise<JevRerankResult<T>> {
  if ((env?.DISCOVER_JEV_PERSONALIZED_RERANK || "").trim().toLowerCase() !== "true") {
    return { ordered: candidates, usedJev: false, reason: "feature_disabled" };
  }
  if (!isJevConfigured(env) || candidates.length === 0 || preferredTopics.length === 0) {
    return { ordered: candidates, usedJev: false, reason: "unconfigured_or_cold_start" };
  }

  const head = candidates.slice(0, Math.min(maxCandidates, 10));
  const tail = candidates.slice(head.length);

  // Read monthly budget ledger ONCE per request (reusing prefetched promise when available).
  // Personalized reranking is optional: if accounting storage is unavailable/corrupt, degrade
  // to the deterministic ranked candidates rather than failing the whole Discover feed.
  const now = new Date();
  const capUsd = resolveJevBudgetCapUsd(env);
  let preloadedLedger: JevBudgetLedger;
  try {
    const candidate = options?.preloadedLedgerPromise
      ? await options.preloadedLedgerPromise
      : null;
    preloadedLedger =
      candidate && candidate.month === currentBudgetMonth(now)
        ? candidate
        : await readJevBudgetLedger(env, now);
  } catch (error) {
    console.error(
      JSON.stringify({
        event: "jev_budget_ledger_read_failed",
        error: error instanceof Error ? error.message.slice(0, 200) : String(error).slice(0, 200),
      })
    );
    return { ordered: candidates, usedJev: false, reason: "budget_ledger_unavailable" };
  }
  const estimatedTokens = 350 + head.length * 140;
  if (preloadedLedger.estimated_cost_usd + estimateJevCostUsd(estimatedTokens) > capUsd) {
    return { ordered: candidates, usedJev: false, reason: "budget_exceeded" };
  }

  const candidateState: Record<string, Record<string, unknown>> = {};
  const questions: Record<string, JevQuestion> = {};
  for (let i = 0; i < head.length; i += 1) {
    const key = `c${i}`;
    const item = head[i];
    const cleanSummary = item.summary.trim();
    candidateState[key] = {
      title: item.title.slice(0, 220),
      source: item.source_name.slice(0, 80),
      topics: item.topics.slice(0, 4),
      ...(cleanSummary.length >= 25 ? { excerpt: cleanSummary.slice(0, 320) } : {}),
    };
    questions[`rel_${key}`] = {
      type: "noul",
      instructions: `Does \`candidates.${key}\` directly cover one or more topics in \`reader_topics\`?`,
      criteria: {
        true: "The item's subject matter directly covers one or more topics in `reader_topics`.",
        false: "The item covers unrelated topics or only mentions a topic in passing.",
      },
    };
    if (!item.jev_assessed) {
      questions[`standalone_${key}`] = {
        type: "noul",
        instructions: `Is \`candidates.${key}\` a self-contained article, essay, report, or podcast episode rather than an open thread, AMA, classifieds post, housekeeping notice, or empty link stub?`,
        criteria: {
          true: "Self-contained essay, journalism, technical guide, or podcast episode readable on its own.",
          false:
            "Open thread, AMA, comment discussion prompt, classifieds or job board, newsletter housekeeping notice, bare link roundup, or empty teaser stub.",
        },
      };
    }
  }

  const outcome = await callJevSystemOne(
    env,
    {
      reader_topics: preferredTopics.slice(0, 8),
      candidates: candidateState,
    },
    questions,
    {
      timeoutMs: 4_500,
      maxRetries: 0,
      estimatedInputTokens: estimatedTokens,
      now,
      preloadedLedger,
      skipBudgetWrite: true,
      action: "discover:jev_personalized_rerank",
    }
  );

  if (!outcome.ok || !outcome.response) {
    return {
      ordered: candidates,
      usedJev: false,
      reason: outcome.unavailableReason || "jev_unavailable",
    };
  }

  if (outcome.response.usage.input_tokens > 0 || outcome.response.usage.output_tokens > 0) {
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(
        recordJevUsageBatch(env, [outcome.response.usage], now).catch((error) => {
          console.error(
            JSON.stringify({
              event: "jev_budget_ledger_write_failed",
              error: error instanceof Error ? error.message.slice(0, 200) : String(error).slice(0, 200),
            })
          );
        })
      );
    } else {
      await recordJevUsageBatch(env, [outcome.response.usage], now);
    }
  }

  const answers = outcome.response.answers;
  const scores = new Map<string, number>();
  const rejectedIds = new Set<string>();
  const scored: Array<{ item: T; score: number }> = [];

  for (let i = 0; i < head.length; i += 1) {
    const key = `c${i}`;
    const item = head[i];
    const itemKey = item.canonical_url || item.id;
    const relAns = answers[`rel_${key}`];
    const standaloneAns = answers[`standalone_${key}`];

    const relProb = relAns?.type === "noul" ? Math.max(0, Math.min(1, relAns.noul)) : 0.5;
    const standaloneProb =
      standaloneAns?.type === "noul" ? Math.max(0, Math.min(1, standaloneAns.noul)) : null;

    // Fail closed: reject unassessed items that Jev flags as non-standalone (e.g. Open Thread / AMA / stub)
    if (!item.jev_assessed && standaloneProb !== null && standaloneProb <= 0.3) {
      rejectedIds.add(itemKey);
      continue;
    }

    const qualityPrior =
      item.jev_assessed && typeof item.jev_composite_score === "number"
        ? item.jev_composite_score
        : standaloneProb ?? 0.65;
    const combinedScore = Number((relProb * 0.7 + qualityPrior * 0.3).toFixed(4));
    scores.set(itemKey, combinedScore);
    scored.push({ item, score: combinedScore });
  }

  scored.sort((a, b) => b.score - a.score);
  return {
    ordered: [...scored.map((s) => s.item), ...tail],
    scores,
    rejectedIds,
    usedJev: true,
  };
}
