import { normalizeCacheText, scheduleR2Write, sha256Hex } from "./r2-cache";
import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";

export const CANONICAL_TOPICS = [
  "ai",
  "tech",
  "software-engineering",
  "business",
  "startups",
  "economics",
  "science",
  "philosophy",
  "psychology",
  "culture",
  "classic-longform",
] as const;

export type CanonicalTopic = (typeof CANONICAL_TOPICS)[number];

const CANONICAL_TOPIC_SET: ReadonlySet<string> = new Set<string>(CANONICAL_TOPICS);

export const GEMINI_DECISION_MODEL = "gemini-decision-1" as const;
export const DEFAULT_SECONDARY_PROBABILITY_THRESHOLD = 0.22;
export const DEFAULT_MAX_TAGS = 2;
export const MAX_INPUT_CONTENT_CHARS = 1200;

const DEFAULT_CF_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace";
const DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway";

export const CANONICAL_TOPIC_CRITERIA: Record<CanonicalTopic, string> = {
  ai: "Artificial intelligence, LLMs, machine learning, neural networks, robotics, and AI agents or policy.",
  tech: "Consumer technology, hardware, platforms, semiconductors, cybersecurity, and internet infrastructure.",
  "software-engineering":
    "Programming, software architecture, databases, systems engineering, developer tools, and DevOps.",
  business:
    "Corporate strategy, finance, markets, management, industry analysis, and supply chains.",
  startups:
    "Venture capital, founders, fundraising, product-market fit, early-stage company building, and SaaS growth.",
  economics:
    "Macroeconomics, monetary or fiscal policy, trade, labor markets, inflation, and economic theory.",
  science:
    "Physics, biology, medicine, neuroscience, climate, astronomy, mathematics, and empirical scientific research.",
  philosophy:
    "Ethics, epistemology, logic, political philosophy, meaning, aesthetics, and history of ideas.",
  psychology:
    "Cognitive science, behavioral psychology, decision-making, mental health, habits, and human behavior.",
  culture:
    "Art, literature, film, music, media, design, society, sports, food, and cultural criticism.",
  "classic-longform":
    "Timeless literary essays, investigative journalism, historical narratives, memoirs, and enduring long-form writing.",
};

export interface ClassifyEnv {
  CONTENT_BUCKET?: R2Bucket;
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
}

export interface ArticleClassificationInput {
  title?: string;
  content?: string;
  summary?: string;
  url?: string;
}

export interface ClassifyOptions {
  timeoutMs?: number;
  secondaryThreshold?: number;
  maxTags?: number;
}

export interface TopicClassificationResult {
  tags: CanonicalTopic[];
  scores: Partial<Record<CanonicalTopic, number>>;
  confidence?: number;
  provider: "gemini_decisions";
  model: typeof GEMINI_DECISION_MODEL;
  status: "ok" | "unavailable";
  cached?: boolean;
  error_code?: string;
  latency_ms: number;
}

export function isCanonicalTopic(value: string): value is CanonicalTopic {
  return CANONICAL_TOPIC_SET.has(value);
}

export function buildClassificationInputText(input: ArticleClassificationInput): string {
  const title = (input.title || "").replace(/\s+/g, " ").trim();
  const rawBody = (input.content || input.summary || "").replace(/\s+/g, " ").trim();
  const excerpt = rawBody.slice(0, MAX_INPUT_CONTENT_CHARS).trim();
  const parts: string[] = [];
  if (title) {
    parts.push(`Title: ${title}`);
  }
  if (excerpt) {
    parts.push(excerpt);
  }
  return parts.join("\n\n").trim();
}

export function buildDecisionsRequestPayload(inputText: string): {
  model: typeof GEMINI_DECISION_MODEL;
  input: string;
  questions: {
    primary_topic: {
      type: "choice";
      instructions: string;
      criteria: Record<CanonicalTopic, string>;
    };
  };
} {
  return {
    model: GEMINI_DECISION_MODEL,
    input: inputText,
    questions: {
      primary_topic: {
        type: "choice",
        instructions: "Which primary topic best categorizes this article?",
        criteria: { ...CANONICAL_TOPIC_CRITERIA },
      },
    },
  };
}

function clampUnitProbability(value: unknown): number | null {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    return null;
  }
  if (value < 0 || value > 1) {
    return null;
  }
  return Math.round(value * 10000) / 10000;
}

export function parseDecisionsResponse(
  data: unknown,
  secondaryThreshold: number = DEFAULT_SECONDARY_PROBABILITY_THRESHOLD,
  maxTags: number = DEFAULT_MAX_TAGS
): {
  tags: CanonicalTopic[];
  scores: Partial<Record<CanonicalTopic, number>>;
  confidence?: number;
} {
  const threshold = Number.isFinite(secondaryThreshold)
    ? Math.max(0, Math.min(1, secondaryThreshold))
    : DEFAULT_SECONDARY_PROBABILITY_THRESHOLD;
  const cap = Math.max(1, Math.min(CANONICAL_TOPICS.length, Math.floor(maxTags)));

  const scored = new Map<CanonicalTopic, number>();
  let explicitWinner: CanonicalTopic | null = null;
  let overallConfidence: number | undefined;

  if (data && typeof data === "object") {
    const root = data as Record<string, unknown>;
    const container = (root.answers ?? root.decisions ?? root.results ?? root) as Record<string, unknown>;
    const primaryObj =
      container && typeof container === "object" && !Array.isArray(container)
        ? ((container.primary_topic ?? container) as Record<string, unknown>)
        : null;

    if (primaryObj && typeof primaryObj === "object") {
      const parsedConfidence = clampUnitProbability(primaryObj.confidence);
      if (parsedConfidence !== null) {
        overallConfidence = parsedConfidence;
      }

      if (typeof primaryObj.choice === "string") {
        const normalizedChoice = primaryObj.choice.trim().toLowerCase();
        if (isCanonicalTopic(normalizedChoice)) {
          explicitWinner = normalizedChoice;
        }
      }

      if (primaryObj.probabilities && typeof primaryObj.probabilities === "object") {
        for (const [rawKey, rawProb] of Object.entries(
          primaryObj.probabilities as Record<string, unknown>
        )) {
          const key = rawKey.trim().toLowerCase();
          if (!isCanonicalTopic(key)) continue;
          const prob = clampUnitProbability(rawProb);
          if (prob !== null) {
            scored.set(key, prob);
          }
        }
      }
    }
  }

  const ranked = Array.from(scored.entries()).sort((a, b) => {
    if (b[1] !== a[1]) return b[1] - a[1];
    return CANONICAL_TOPICS.indexOf(a[0]) - CANONICAL_TOPICS.indexOf(b[0]);
  });

  const scores: Partial<Record<CanonicalTopic, number>> = {};
  for (const [topic, prob] of ranked) {
    scores[topic] = prob;
  }

  const tags: CanonicalTopic[] = [];

  if (explicitWinner) {
    const winnerProb = scored.get(explicitWinner);
    if (winnerProb === undefined || winnerProb >= threshold) {
      tags.push(explicitWinner);
    }
  } else if (ranked.length > 0 && ranked[0][1] >= threshold) {
    tags.push(ranked[0][0]);
  }

  for (const [topic, prob] of ranked) {
    if (tags.length >= cap) break;
    if (tags.includes(topic)) continue;
    if (prob >= threshold) {
      tags.push(topic);
    }
  }

  return {
    tags,
    scores,
    ...(overallConfidence !== undefined ? { confidence: overallConfidence } : {}),
  };
}

export function buildAiGatewayDecisionsUrl(env?: ClassifyEnv): string {
  const accountId = (
    env?.CF_ACCOUNT_ID ||
    env?.CF_AI_GATEWAY_ACCOUNT_ID ||
    DEFAULT_CF_ACCOUNT_ID
  ).trim();
  const gatewayId = (
    env?.CF_AIG_GATEWAY_ID ||
    env?.CF_AI_GATEWAY_ID ||
    DEFAULT_CF_AIG_GATEWAY_ID
  ).trim();
  return `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-ai-studio/v1beta/decisions`;
}

/**
 * Classifies an article into 0–2 canonical topics using ONLY the Gemini Decisions API
 * (`gemini-decision-1`, `type: "choice"`) routed via Cloudflare AI Gateway `google-ai-studio` BYOK.
 *
 * Fails closed cleanly on missing token, non-200 HTTP response (including 401/402/403/500),
 * timeout, or network error without ever falling back to generative models.
 */
export async function classifyArticleTopics(
  input: ArticleClassificationInput,
  env?: ClassifyEnv,
  options: ClassifyOptions = {},
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<TopicClassificationResult> {
  const startedAt = Date.now();
  const inputText = buildClassificationInputText(input);
  if (!inputText) {
    return {
      tags: [],
      scores: {},
      provider: "gemini_decisions",
      model: GEMINI_DECISION_MODEL,
      status: "unavailable",
      error_code: "EMPTY_INPUT",
      latency_ms: Math.max(0, Date.now() - startedAt),
    };
  }

  const timeoutMs = Math.max(200, Math.min(10_000, Math.floor(options.timeoutMs ?? 4000)));
  const secondaryThreshold = options.secondaryThreshold ?? DEFAULT_SECONDARY_PROBABILITY_THRESHOLD;
  const maxTags = options.maxTags ?? DEFAULT_MAX_TAGS;

  let r2Key: string | null = null;
  if (env?.CONTENT_BUCKET) {
    const hash = await sha256Hex(
      `${GEMINI_DECISION_MODEL}|${secondaryThreshold}|${maxTags}|${normalizeCacheText(inputText)}`
    );
    r2Key = `cache/classify/v1/${hash}.json`;
    try {
      const cachedObj = await env.CONTENT_BUCKET.get(r2Key);
      if (cachedObj) {
        const cached = (await cachedObj.json()) as {
          tags?: CanonicalTopic[];
          scores?: Partial<Record<CanonicalTopic, number>>;
          confidence?: number;
        };
        if (Array.isArray(cached.tags) && cached.scores && typeof cached.scores === "object") {
          return {
            tags: cached.tags,
            scores: cached.scores,
            ...(cached.confidence !== undefined ? { confidence: cached.confidence } : {}),
            provider: "gemini_decisions",
            model: GEMINI_DECISION_MODEL,
            status: "ok",
            cached: true,
            latency_ms: Math.max(0, Date.now() - startedAt),
          };
        }
      }
    } catch {
      // Ignore R2 read errors and fall through to upstream Decisions API
    }
  }

  const cfAigToken = (env?.CF_AIG_TOKEN || "").trim();
  if (!cfAigToken) {
    return {
      tags: [],
      scores: {},
      provider: "gemini_decisions",
      model: GEMINI_DECISION_MODEL,
      status: "unavailable",
      error_code: "MISSING_AIG_TOKEN",
      latency_ms: Math.max(0, Date.now() - startedAt),
    };
  }

  const endpoint = buildAiGatewayDecisionsUrl(env);
  const payload = buildDecisionsRequestPayload(inputText);

  try {
    const resp = await fetch(endpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "cf-aig-authorization": `Bearer ${cfAigToken}`,
        "cf-aig-metadata": edgeAIGatewayMetadata("classify:article", "system_library_backfill"),
      },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(timeoutMs),
    });

    if (!resp.ok) {
      return {
        tags: [],
        scores: {},
        provider: "gemini_decisions",
        model: GEMINI_DECISION_MODEL,
        status: "unavailable",
        error_code: `HTTP_${resp.status}`,
        latency_ms: Math.max(0, Date.now() - startedAt),
      };
    }

    const data = await resp.json();
    const { tags, scores, confidence } = parseDecisionsResponse(data, secondaryThreshold, maxTags);
    if (env?.CONTENT_BUCKET && r2Key) {
      await scheduleR2Write(
        ctx,
        env.CONTENT_BUCKET.put(
          r2Key,
          JSON.stringify({
            tags,
            scores,
            ...(confidence !== undefined ? { confidence } : {}),
            provider: "gemini_decisions",
            model: GEMINI_DECISION_MODEL,
            cached_at: new Date().toISOString(),
          }),
          { httpMetadata: { contentType: "application/json; charset=utf-8" } }
        )
      );
    }
    return {
      tags,
      scores,
      ...(confidence !== undefined ? { confidence } : {}),
      provider: "gemini_decisions",
      model: GEMINI_DECISION_MODEL,
      status: "ok",
      cached: false,
      latency_ms: Math.max(0, Date.now() - startedAt),
    };
  } catch (err) {
    const isTimeout =
      err instanceof Error &&
      (err.name === "TimeoutError" || err.name === "AbortError");
    return {
      tags: [],
      scores: {},
      provider: "gemini_decisions",
      model: GEMINI_DECISION_MODEL,
      status: "unavailable",
      error_code: isTimeout ? "TIMEOUT" : "NETWORK_ERROR",
      latency_ms: Math.max(0, Date.now() - startedAt),
    };
  }
}

export async function handleClassifyArticle(
  request: Request,
  env?: ClassifyEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  let body: {
    title?: unknown;
    content?: unknown;
    summary?: unknown;
    url?: unknown;
    secondary_threshold?: unknown;
    max_tags?: unknown;
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json(
      { code: "INVALID_JSON", message: "Request body must be valid JSON" },
      { status: 400 }
    );
  }

  const title = typeof body.title === "string" ? body.title.trim() : "";
  const content = typeof body.content === "string" ? body.content.trim() : "";
  const summary = typeof body.summary === "string" ? body.summary.trim() : "";
  const url = typeof body.url === "string" ? body.url.trim() : undefined;

  if (!title && !content && !summary) {
    return Response.json(
      {
        code: "INVALID_REQUEST",
        message: "At least one of title, content, or summary is required",
      },
      { status: 400 }
    );
  }

  const secondaryThreshold =
    typeof body.secondary_threshold === "number" && Number.isFinite(body.secondary_threshold)
      ? body.secondary_threshold
      : DEFAULT_SECONDARY_PROBABILITY_THRESHOLD;
  const maxTags =
    typeof body.max_tags === "number" && Number.isFinite(body.max_tags)
      ? Math.max(1, Math.min(DEFAULT_MAX_TAGS, Math.floor(body.max_tags)))
      : DEFAULT_MAX_TAGS;

  const result = await classifyArticleTopics(
    { title, content, summary, url },
    env,
    {
      timeoutMs: 4000,
      secondaryThreshold,
      maxTags,
    },
    ctx
  );

  return Response.json(result, {
    status: 200,
    headers: {
      "Cache-Control": "no-store",
    },
  });
}
