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

export const DEFAULT_JEV_BASE_URL = "https://api.typesafe.ai";
export const DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace";
export const DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway";
export const DEFAULT_JEV_MODEL = "jev-1.14.0";
export const JEV_INPUT_PRICE_PER_MILLION_USD = 0.042;
export const DEFAULT_JEV_MONTHLY_BUDGET_USD = 5.0;
export const DEFAULT_JEV_TIMEOUT_MS = 10_000;
export const JEV_ARTICLE_INTEL_VERSION = "article_intel_v1";
export const JEV_RERANK_VERSION = "rerank_v1";

export interface AiBindingLike {
  run: (
    model: string,
    inputs: Record<string, unknown>,
    options?: { gateway?: { id: string } }
  ) => Promise<unknown>;
}

export interface JevEnv {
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

export async function readJevBudgetLedger(
  env?: JevEnv,
  now: Date = new Date()
): Promise<JevBudgetLedger> {
  const month = currentBudgetMonth(now);
  const empty: JevBudgetLedger = {
    month,
    input_tokens: 0,
    output_tokens: 0,
    estimated_cost_usd: 0,
    calls: 0,
    updated_at: now.toISOString(),
  };
  if (!env?.CONTENT_BUCKET) return empty;
  try {
    const obj = await env.CONTENT_BUCKET.get(budgetLedgerKey(month));
    if (!obj) return empty;
    const parsed = (await obj.json()) as Partial<JevBudgetLedger>;
    return {
      month,
      input_tokens: typeof parsed.input_tokens === "number" ? parsed.input_tokens : 0,
      output_tokens: typeof parsed.output_tokens === "number" ? parsed.output_tokens : 0,
      estimated_cost_usd:
        typeof parsed.estimated_cost_usd === "number" ? parsed.estimated_cost_usd : 0,
      calls: typeof parsed.calls === "number" ? parsed.calls : 0,
      updated_at: typeof parsed.updated_at === "string" ? parsed.updated_at : now.toISOString(),
    };
  } catch {
    return empty;
  }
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

  // Single per-request R2 read-modify-write (NEVER use module-global Promise chains in Cloudflare Workers —
  // cross-request Promises trigger Error 1101 under `handle_cross_request_promise_resolution`).
  const ledger = await readJevBudgetLedger(env, now);
  const updated: JevBudgetLedger = {
    month: ledger.month,
    input_tokens: ledger.input_tokens + totalInput,
    output_tokens: ledger.output_tokens + totalOutput,
    estimated_cost_usd: Number((ledger.estimated_cost_usd + totalCost).toFixed(8)),
    calls: ledger.calls + usages.length,
    updated_at: now.toISOString(),
  };
  await env.CONTENT_BUCKET.put(budgetLedgerKey(ledger.month), JSON.stringify(updated), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
  }).catch(() => {});
  return totalCost;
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
  const projectedCost = estimateJevCostUsd(options?.estimatedInputTokens ?? 1_200);
  if (ledger.estimated_cost_usd + projectedCost > capUsd) {
    return {
      ok: false,
      routeMode: transport.mode,
      estimatedCostUsd: 0,
      unavailableReason: "budget_exceeded",
    };
  }

  const rawModel = (options?.model || env?.JEV_MODEL || DEFAULT_JEV_MODEL).trim();
  const maxRetries = Math.max(0, Math.min(2, options?.maxRetries ?? 1));

  // Native Cloudflare Workers AI Binding (`env.AI.run("typesafe/jev-1.14.0", { state, questions }, { gateway })`)
  if (transport.mode === "cloudflare_ai_binding" && env?.AI) {
    const bindingModel = rawModel.includes("/") ? rawModel : `typesafe/${rawModel}`;
    let lastErrorDetail = "binding_error";
    for (let attempt = 0; attempt <= maxRetries; attempt += 1) {
      try {
        const raw = await env.AI.run(
          bindingModel,
          { state, questions },
          { gateway: { id: transport.gatewayId } }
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
        const cost = options?.skipBudgetWrite
          ? estimateJevCostUsd(parsed.usage.input_tokens)
          : await recordJevUsage(env, parsed.usage, now);
        return {
          ok: true,
          routeMode: "cloudflare_ai_binding",
          httpStatus: 200,
          response: parsed,
          estimatedCostUsd: cost,
        };
      } catch (err) {
        lastErrorDetail = err instanceof Error ? err.message.slice(0, 240) : String(err).slice(0, 240);
        if (lastErrorDetail.includes("429") || lastErrorDetail.toLowerCase().includes("rate limit")) {
          if (attempt < maxRetries) {
            await new Promise((resolve) => setTimeout(resolve, 600));
            continue;
          }
          return {
            ok: false,
            routeMode: "cloudflare_ai_binding",
            estimatedCostUsd: 0,
            httpStatus: 429,
            errorDetail: lastErrorDetail,
            unavailableReason: "rate_limited",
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
        const usage: JevUsage = {
          input_tokens: typeof data.usage?.input_tokens === "number" ? data.usage.input_tokens : 0,
          output_tokens: typeof data.usage?.output_tokens === "number" ? data.usage.output_tokens : 0,
        };
        const cost = options?.skipBudgetWrite
          ? estimateJevCostUsd(usage.input_tokens)
          : await recordJevUsage(env, usage, now);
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

      if (resp.status === 429) {
        lastReason = "rate_limited";
        if (attempt < maxRetries) {
          const delayMs = parseRetryAfterMs(resp.headers.get("Retry-After"));
          await new Promise((resolve) => setTimeout(resolve, delayMs));
          continue;
        }
        return {
          ok: false,
          routeMode: transport.mode,
          estimatedCostUsd: 0,
          httpStatus: 429,
          errorDetail: lastErrorDetail,
          unavailableReason: "rate_limited",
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
}

export interface JevArticleIntelInput {
  title: string;
  summary: string;
  source_name: string;
  source_domain: string;
  content_kind?: string;
}

export interface JevArticleIntelDecision {
  ok: boolean;
  routeMode: JevRouteMode;
  primaryTopic?: string;
  secondaryTopics: string[];
  compositeScore?: number;
  triageAction: "pass" | "downrank" | "suppress_from_discover" | "uncertain";
  inputTokens: number;
  outputTokens: number;
  estimatedCostUsd: number;
  httpStatus?: number;
  errorDetail?: string;
}

const JEV_DISCOVER_TOPIC_CRITERIA: Record<string, string> = {
  ai: "Artificial intelligence, LLMs, machine learning, AI agents, robotics, or AI policy.",
  tech: "Consumer technology, hardware, platforms, semiconductors, cybersecurity, or internet infrastructure.",
  engineering: "Programming, distributed systems, databases, software architecture, or developer tools.",
  business: "Corporate strategy, startups, finance, markets, leadership, or industry analysis.",
  economics: "Macroeconomics, trade, fiscal/monetary policy, labor markets, or economic research.",
  science: "Physics, biology, medicine, climate, space, neuroscience, or empirical research.",
  philosophy: "Ethics, epistemology, logic, political philosophy, or history of ideas.",
  psychology: "Cognitive science, behavioral psychology, decision-making, or human behavior.",
  history: "Historical narratives, biographies, or archival/societal history.",
  culture: "Literature, media, arts, design, journalism, or cultural criticism.",
  "classic-longform": "Enduring literary essays, investigative features, or timeless memoirs.",
};

/**
 * Single-pass bundled Jev Article Intelligence (topic + anti-slop + depth score).
 * Metadata-only items NEVER auto-suppress (max action: downrank).
 */
export async function classifyDiscoverArticleWithJev(
  env: JevEnv | undefined,
  item: JevArticleIntelInput,
  options?: {
    preloadedLedger?: JevBudgetLedger;
    skipBudgetWrite?: boolean;
  }
): Promise<JevArticleIntelDecision> {
  const hasSummary = item.summary.trim().length >= 40;
  const evidenceLevel = hasSummary ? "excerpt" : "metadata_only";
  const outcome = await callJevSystemOne(
    env,
    {
      title: item.title.slice(0, 280),
      source: item.source_name.slice(0, 120),
      domain: item.source_domain.slice(0, 120),
      content_kind: item.content_kind || "article",
      evidence_level: evidenceLevel,
      ...(hasSummary ? { description: item.summary.slice(0, 500) } : {}),
    },
    {
      is_promotional_dominant: {
        type: "noul",
        instructions:
          "Is the primary purpose of this item advertising, sales copy, or affiliate promotion rather than informing the reader?",
        criteria: {
          true: "Primarily a product pitch, affiliate listicle, SEO landing page, or ad disguised as an article.",
          false:
            "Primarily informative reporting, essay, tutorial, opinion, or podcast — even if sponsored or self-linked.",
        },
      },
      is_seo_filler_or_repetitive: {
        type: "noul",
        instructions:
          "Does this item read like hollow SEO filler or repetitive clickbait with negligible substance?",
        criteria: {
          true: "Generic truisms, clickbait teasing, or keyword filler lacking concrete facts or argument.",
          false: "Communicates real news, technical guide, clear opinion, or structured analysis.",
        },
      },
      has_substantive_information: {
        type: "noul",
        instructions:
          "Does this item provide concrete facts, original reporting, technical explanation, or reasoned argument?",
        criteria: {
          true: "Contains specific facts, data, technical depth, original reporting, or clear thesis.",
          false: "Contains only vague teasing, promotional claims, or hollow boilerplate.",
        },
      },
      fits_canonical_topic: {
        type: "noul",
        instructions: "Does this item clearly belong to one of ReaderPod's editorial reading topics?",
        criteria: {
          true: "Clearly fits one or more canonical editorial topics.",
          false: "Outside editorial scope or too vague to categorize.",
        },
      },
      primary_topic: {
        type: "choice",
        instructions: "Which single canonical topic best describes this item?",
        criteria: JEV_DISCOVER_TOPIC_CRITERIA,
      },
      substantive_depth_score: {
        type: "score",
        instructions: "Rate the substantive information and analytical depth evidenced in the item.",
        criteria: [
          "Promotional shell or empty link-bait with almost no concrete information.",
          "Brief update or light overview with limited supporting detail.",
          "Solid reporting, clear guide, or structured analysis with concrete evidence.",
          "Deep original investigation, technical synthesis, or enduring essay.",
        ],
      },
    },
    {
      timeoutMs: 8_000,
      maxRetries: 1,
      estimatedInputTokens: 900,
      preloadedLedger: options?.preloadedLedger,
      skipBudgetWrite: options?.skipBudgetWrite,
    }
  );

  if (!outcome.ok || !outcome.response) {
    return {
      ok: false,
      routeMode: outcome.routeMode,
      secondaryTopics: [],
      triageAction: "pass",
      inputTokens: 0,
      outputTokens: 0,
      estimatedCostUsd: 0,
      httpStatus: outcome.httpStatus,
      errorDetail: outcome.errorDetail || outcome.unavailableReason,
    };
  }

  const ans = outcome.response.answers;
  const pPromo = ans.is_promotional_dominant?.type === "noul" ? ans.is_promotional_dominant.noul : 0;
  const pSeo =
    ans.is_seo_filler_or_repetitive?.type === "noul" ? ans.is_seo_filler_or_repetitive.noul : 0;
  const pSub =
    ans.has_substantive_information?.type === "noul" ? ans.has_substantive_information.noul : 0.6;
  const pFits = ans.fits_canonical_topic?.type === "noul" ? ans.fits_canonical_topic.noul : 0.7;
  const depthRaw =
    ans.substantive_depth_score?.type === "score" ? ans.substantive_depth_score.score : 1.8;

  let primaryTopic: string | undefined;
  const secondaryTopics: string[] = [];
  if (pFits >= 0.55 && ans.primary_topic?.type === "choice") {
    const winner = ans.primary_topic.choice;
    if (winner in JEV_DISCOVER_TOPIC_CRITERIA) {
      primaryTopic = winner;
      for (const [k, prob] of Object.entries(ans.primary_topic.probabilities || {}).sort(
        (a, b) => b[1] - a[1]
      )) {
        if (k !== winner && k in JEV_DISCOVER_TOPIC_CRITERIA && prob >= 0.22 && secondaryTopics.length < 2) {
          secondaryTopics.push(k);
        }
      }
    }
  }

  const compositeScore = Number(
    Math.max(
      0,
      Math.min(
        1,
        (depthRaw / 3) * 0.45 + pSub * 0.25 + (1 - pPromo) * 0.15 + (1 - pSeo) * 0.15
      )
    ).toFixed(4)
  );

  const highSlop = (pPromo >= 0.88 || pSeo >= 0.88) && pSub <= 0.25;
  let triageAction: JevArticleIntelDecision["triageAction"] = "pass";
  if (highSlop && hasSummary) {
    triageAction = "suppress_from_discover";
  } else if (highSlop || pPromo >= 0.65 || pSeo >= 0.65) {
    triageAction = "downrank";
  } else if (pSub >= 0.35 && pSub <= 0.65 && (pPromo >= 0.45 || pSeo >= 0.45)) {
    triageAction = "uncertain";
  }

  return {
    ok: true,
    routeMode: outcome.routeMode,
    primaryTopic,
    secondaryTopics,
    compositeScore,
    triageAction,
    inputTokens: outcome.response.usage.input_tokens,
    outputTokens: outcome.response.usage.output_tokens,
    estimatedCostUsd: outcome.estimatedCostUsd,
    httpStatus: outcome.httpStatus,
  };
}

export interface JevRerankItemInput {
  id: string;
  title: string;
  summary: string;
  source_name: string;
  topics: string[];
}

/**
 * Selective personalized reranking via TypeSafe Jev (disabled unless explicitly opted in via
 * `DISCOVER_JEV_PERSONALIZED_RERANK=true` and native `env.AI` binding or `TYPESAFE_API_KEY` + budget allow).
 * Receives ONLY anonymized topic preferences — NEVER user IDs or private history.
 */
export async function rerankCandidatesWithJev<T extends JevRerankItemInput>(
  env: JevEnv | undefined,
  preferredTopics: string[],
  candidates: T[],
  maxCandidates: number = 10,
  ctx?: ExecutionContext
): Promise<{ ordered: T[]; usedJev: boolean; reason?: string }> {
  if ((env?.DISCOVER_JEV_PERSONALIZED_RERANK || "").trim().toLowerCase() !== "true") {
    return { ordered: candidates, usedJev: false, reason: "feature_disabled" };
  }
  if (!isJevConfigured(env) || candidates.length === 0 || preferredTopics.length === 0) {
    return { ordered: candidates, usedJev: false, reason: "unconfigured_or_cold_start" };
  }

  const head = candidates.slice(0, Math.min(maxCandidates, 10));
  const tail = candidates.slice(head.length);

  // Read monthly budget ledger ONCE per request instead of 8x serial R2 roundtrips.
  const now = new Date();
  const capUsd = resolveJevBudgetCapUsd(env);
  const preloadedLedger = await readJevBudgetLedger(env, now);
  if (preloadedLedger.estimated_cost_usd + estimateJevCostUsd(800) > capUsd) {
    return { ordered: candidates, usedJev: false, reason: "budget_exceeded" };
  }

  const outcomes = await Promise.all(
    head.map((item) =>
      callJevSystemOne(
        env,
        {
          reader_topics: preferredTopics.slice(0, 8),
          candidate: {
            title: item.title,
            summary: item.summary.slice(0, 400),
            source: item.source_name,
            topics: item.topics.slice(0, 5),
          },
        },
        {
          relevance: {
            type: "score",
            instructions: "How strongly does `candidate` match `reader_topics` with substantive reading value?",
            criteria: [
              "Unrelated to reader topics or shallow filler",
              "Tangentially related to reader topics",
              "Directly relevant to reader topics with solid substance",
              "Strongly aligned with reader topics and deep original insight",
            ],
          },
          substantive: {
            type: "noul",
            instructions: "Does `candidate` appear to offer substantive facts, analysis, or perspective?",
            criteria: {
              true: "Contains concrete reporting, technical insight, essay argument, or original perspective",
              false: "Purely promotional, clickbait, or empty link-bait with no substantive content",
            },
          },
        },
        {
          timeoutMs: 4_000,
          maxRetries: 0,
          estimatedInputTokens: 800,
          now,
          preloadedLedger,
          skipBudgetWrite: true,
        }
      )
    )
  );

  let anySucceeded = false;
  let hardStopReason: string | undefined;
  const batchUsages: JevUsage[] = [];
  const scored: Array<{ item: T; score: number }> = [];
  for (let i = 0; i < head.length; i += 1) {
    const item = head[i];
    const outcome = outcomes[i];
    if (!outcome.ok || !outcome.response) {
      if (outcome.unavailableReason === "budget_exceeded" || outcome.unavailableReason === "rate_limited") {
        hardStopReason = outcome.unavailableReason;
      }
      scored.push({ item, score: 1.5 });
      continue;
    }
    anySucceeded = true;
    batchUsages.push(outcome.response.usage);
    const rel = outcome.response.answers.relevance;
    const sub = outcome.response.answers.substantive;
    const relScore = rel && rel.type === "score" ? rel.score : 1.5;
    const subProb = sub && sub.type === "noul" ? sub.noul : 0.5;
    scored.push({ item, score: relScore * 0.75 + subProb * 0.75 });
  }

  if (batchUsages.length > 0) {
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(recordJevUsageBatch(env, batchUsages, now).catch(() => {}));
    } else {
      await recordJevUsageBatch(env, batchUsages, now);
    }
  }

  if (!anySucceeded) {
    return { ordered: candidates, usedJev: false, reason: hardStopReason || "jev_unavailable" };
  }

  scored.sort((a, b) => b.score - a.score);
  return {
    ordered: [...scored.map((s) => s.item), ...tail],
    usedJev: true,
  };
}
