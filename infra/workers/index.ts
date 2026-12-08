import { Container, getContainer } from "@cloudflare/containers";
import {
  handleIngestionQueue,
  RssIngestionWorkflow,
  type IngestionEnv,
  type IngestionQueueMessage,
} from "../workflows/rss-ingestion";
import {
  renderEmailTemplate,
  type EmailTemplateName,
  type EmailTemplatePayloads,
} from "./email-templates";
import { handlePublicSiteRoute } from "./legal-pages";
import { handleEntityResolve } from "./entity-resolver";
import { handleAuthorResolve } from "./authors";
import { handleWebExtract, isBlocklistedDomain } from "./extract";
import { runApifyGoogleSearch, type SearchResultItem } from "./apify";
import { handleListDynamicVoices } from "./voices";
import { handleOpsCanary, runScheduledSyntheticCanary } from "./canary";
import {
  BLOCK_TRANSLATION_SCHEMA,
  FOLIO_QA_PROMPT_VERSION,
  FOLIO_SUMMARY_PROMPT_VERSION,
  TRANSLATION_PROMPT_VERSION,
  buildBlockTranslationSystemInstruction,
  buildBlockTranslationUserPrompt,
  buildFolioQaSystemInstruction,
  buildSummarySystemInstruction,
} from "./prompts";

export interface Env extends IngestionEnv {
  DJANGO_BACKEND: DurableObjectNamespace<DjangoBackendContainer>;
  EMAIL?: SendEmail;
  INTERNAL_WORKER_SECRET?: string;
  CLERK_ISSUER?: string;
  CLERK_JWKS_URL?: string;
  CLOUDFLARE_R2_BUCKET?: string;
  DATABASE_URL?: string;
  POSTHOG_PROJECT_TOKEN?: string;
  POSTHOG_HOST?: string;
  CF_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AIG_TOKEN?: string;
  CF_AIG_BYOK_ALIAS?: string;
  CF_VERTEX_PROJECT_ID?: string;
  CF_VERTEX_REGION?: string;
  AI_GATEWAY_MODEL?: string;
  APIFY_API_TOKEN?: string;
  EXA_API_KEY?: string;
  FIRECRAWL_API_KEY?: string;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
  PAYWALL_ALLOWLIST_DOMAINS?: string;
  EDGE_REQUIRE_AUTH?: string;
  EDGE_RATE_LIMIT_MAX_PER_MIN?: string;
}

const RATE_LIMIT_WINDOW_MS = 60_000;
const RATE_LIMIT_MAX_KEYS = 2_000;
const DEFAULT_ROUTE_LIMITS: Record<string, number> = {
  extract: 30,
  translation: 40,
  coreader: 25,
  entities: 40,
};

const edgeRateLimitBuckets = new Map<string, number[]>();

export function resetEdgeRateLimitStoreForTests(): void {
  edgeRateLimitBuckets.clear();
}

function getClientIp(request: Request): string {
  const cfIp = (request.headers.get("CF-Connecting-IP") || "").trim();
  if (cfIp) return cfIp;
  const xff = (request.headers.get("X-Forwarded-For") || "").split(",")[0]?.trim() || "";
  if (xff) return xff;
  return "unknown";
}

function hasValidWorkerSecret(request: Request, env: Env): boolean {
  const expected = (env.INTERNAL_WORKER_SECRET || "").trim();
  if (!expected) return false;
  const provided = (request.headers.get("X-Worker-Secret") || "").trim();
  return provided.length > 0 && provided === expected;
}

export function verifyOptionalEdgeAuth(
  request: Request,
  env: Env
): { ok: true; trustedWorker: boolean } | { ok: false; response: Response } {
  if (hasValidWorkerSecret(request, env)) {
    return { ok: true, trustedWorker: true };
  }

  const authHeader = (request.headers.get("Authorization") || "").trim();
  if (authHeader) {
    const match = /^Bearer\s+([A-Za-z0-9._~+/=-]{8,})$/i.exec(authHeader);
    if (!match) {
      return {
        ok: false,
        response: Response.json(
          { code: "UNAUTHORIZED", message: "Malformed Authorization Bearer token" },
          { status: 401, headers: { "WWW-Authenticate": 'Bearer error="invalid_token"' } }
        ),
      };
    }
    return { ok: true, trustedWorker: false };
  }

  if ((env.EDGE_REQUIRE_AUTH || "").trim().toLowerCase() === "true") {
    return {
      ok: false,
      response: Response.json(
        { code: "UNAUTHORIZED", message: "Bearer token or X-Worker-Secret is required" },
        { status: 401, headers: { "WWW-Authenticate": "Bearer" } }
      ),
    };
  }

  return { ok: true, trustedWorker: false };
}

export function checkEdgeRateLimit(
  request: Request,
  env: Env,
  routeGroup: "extract" | "translation" | "coreader" | "entities",
  nowMs: number = Date.now()
): Response | null {
  if (hasValidWorkerSecret(request, env)) {
    return null;
  }

  const configuredMax = Number.parseInt((env.EDGE_RATE_LIMIT_MAX_PER_MIN || "").trim(), 10);
  const limit =
    Number.isFinite(configuredMax) && configuredMax > 0
      ? configuredMax
      : (DEFAULT_ROUTE_LIMITS[routeGroup] ?? 30);

  const clientIp = getClientIp(request);
  const bucketKey = `${routeGroup}:${clientIp}`;
  const cutoff = nowMs - RATE_LIMIT_WINDOW_MS;

  if (edgeRateLimitBuckets.size >= RATE_LIMIT_MAX_KEYS && !edgeRateLimitBuckets.has(bucketKey)) {
    for (const [k, timestamps] of edgeRateLimitBuckets.entries()) {
      const fresh = timestamps.filter((ts) => ts > cutoff);
      if (fresh.length === 0) {
        edgeRateLimitBuckets.delete(k);
      } else {
        edgeRateLimitBuckets.set(k, fresh);
      }
    }
  }

  const existing = (edgeRateLimitBuckets.get(bucketKey) || []).filter((ts) => ts > cutoff);
  if (existing.length >= limit) {
    const oldest = existing[0] ?? nowMs;
    const retryAfterSec = Math.max(1, Math.ceil((oldest + RATE_LIMIT_WINDOW_MS - nowMs) / 1000));
    edgeRateLimitBuckets.set(bucketKey, existing);
    return Response.json(
      {
        code: "RATE_LIMIT_EXCEEDED",
        message: `Rate limit exceeded for ${routeGroup}. Retry after ${retryAfterSec}s.`,
        retry_after_seconds: retryAfterSec,
      },
      {
        status: 429,
        headers: {
          "Retry-After": String(retryAfterSec),
          "X-RateLimit-Limit": String(limit),
          "X-RateLimit-Remaining": "0",
          "X-RateLimit-Reset": String(Math.ceil((oldest + RATE_LIMIT_WINDOW_MS) / 1000)),
          "Cache-Control": "no-store",
        },
      }
    );
  }

  existing.push(nowMs);
  edgeRateLimitBuckets.set(bucketKey, existing);
  return null;
}

export function stripJsonCodeFences(raw: string): string {
  const trimmed = raw.trim();
  const fenced = /^```(?:json)?\s*([\s\S]*?)\s*```$/i.exec(trimmed);
  return fenced ? fenced[1].trim() : trimmed;
}

const VERTEX_MODEL = "gemini-3.8-flash";

type GeminiThinkingLevel = "MINIMAL" | "LOW" | "MEDIUM" | "HIGH";

interface GroundingSource {
  title: string;
  url: string;
}

interface VertexGeminiResult {
  text: string;
  groundingUsed: boolean;
  groundingQueries: string[];
  groundingSources: GroundingSource[];
}

interface VertexGeminiOptions {
  responseMimeType?: string;
  responseSchema?: Record<string, unknown>;
  thinkingLevel?: GeminiThinkingLevel;
  temperature?: number;
  enableGoogleSearch?: boolean;
}

async function callVertexGeminiDetailed(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  options: VertexGeminiOptions = {}
): Promise<VertexGeminiResult> {
  const accountId = env.CF_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || "readerpod-ai-gateway";
  const projectId = env.CF_VERTEX_PROJECT_ID || "crucial-robot-487704-q4";
  const region = env.CF_VERTEX_REGION || "global";
  const token = env.CF_AIG_TOKEN || "";
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-vertex-ai/v1/projects/${projectId}/locations/${region}/publishers/google/models/${VERTEX_MODEL}:generateContent`;
  const generationConfig: Record<string, unknown> = {
    temperature: options.temperature ?? 0.15,
    thinkingConfig: { thinkingLevel: options.thinkingLevel ?? "LOW" },
  };
  if (options.responseMimeType) {
    generationConfig.responseMimeType = options.responseMimeType;
  }
  if (options.responseSchema) {
    generationConfig.responseSchema = options.responseSchema;
  }

  const requestBody: Record<string, unknown> = {
    systemInstruction: { parts: [{ text: systemInstruction }] },
    contents: [{ role: "user", parts: [{ text: userPrompt }] }],
    generationConfig,
  };
  if (options.enableGoogleSearch) {
    requestBody.tools = [{ googleSearch: {} }];
  }

  const resp = await fetch(endpoint, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "cf-aig-authorization": `Bearer ${token}`,
    },
    body: JSON.stringify(requestBody),
  });

  if (!resp.ok) {
    const errText = await resp.text();
    throw new Error(`Vertex AI HTTP ${resp.status}: ${errText.slice(0, 300)}`);
  }

  const data = (await resp.json()) as {
    candidates?: Array<{
      content?: { parts?: Array<{ text?: string }> };
      groundingMetadata?: {
        webSearchQueries?: string[];
        groundingChunks?: Array<{
          web?: { uri?: string; title?: string };
        }>;
      };
    }>;
  };
  const candidate = data.candidates?.[0];
  const text = candidate?.content?.parts?.map((p) => p.text ?? "").join("").trim() || "";
  if (!text) {
    throw new Error("Vertex AI returned empty text");
  }

  const gm = candidate?.groundingMetadata;
  const groundingQueries = Array.isArray(gm?.webSearchQueries)
    ? gm!.webSearchQueries.map((q) => q.trim()).filter(Boolean)
    : [];
  const seenUrls = new Set<string>();
  const groundingSources: GroundingSource[] = [];
  for (const chunk of gm?.groundingChunks || []) {
    const uri = (chunk.web?.uri || "").trim();
    if (!uri || seenUrls.has(uri)) continue;
    seenUrls.add(uri);
    groundingSources.push({
      title: (chunk.web?.title || uri).trim(),
      url: uri,
    });
    if (groundingSources.length >= 6) break;
  }

  return {
    text,
    groundingUsed: groundingSources.length > 0 || groundingQueries.length > 0,
    groundingQueries,
    groundingSources,
  };
}

async function callVertexGemini(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  responseMimeType: string = "application/json",
  responseSchema?: Record<string, unknown>,
  thinkingLevel: GeminiThinkingLevel = "LOW"
): Promise<string> {
  const result = await callVertexGeminiDetailed(env, systemInstruction, userPrompt, {
    responseMimeType,
    responseSchema,
    thinkingLevel,
  });
  return result.text;
}

export function isTranslationQualityValid(
  sourceText: string,
  translatedText: string,
  targetLang: string
): boolean {
  const src = sourceText.trim();
  const dst = translatedText.trim();
  if (!dst) return false;

  const latinCount = (src.match(/[A-Za-z]/g) || []).length;
  // 1. Target script check (prevent returning untranslated English when translating to CJK/JA/KO)
  if (latinCount >= 12) {
    if (targetLang.startsWith("zh")) {
      const hanCount = (dst.match(/[\u4e00-\u9fff]/g) || []).length;
      if (hanCount < 2) return false;
    } else if (targetLang === "ja") {
      const jpCount = (dst.match(/[\u3040-\u30ff\u4e00-\u9fff]/g) || []).length;
      if (jpCount < 2) return false;
    } else if (targetLang === "ko") {
      const koCount = (dst.match(/[\uac00-\ud7af]/g) || []).length;
      if (koCount < 2) return false;
    }
  }

  // 2. Anti-summarization & anti-bloat length ratio check for non-trivial paragraphs
  if (src.length >= 120) {
    const ratio = dst.length / src.length;
    if (targetLang.startsWith("zh") || targetLang === "ja" || targetLang === "ko") {
      // English -> CJK typically compresses to ~0.25x-0.55x chars; reject <0.12x (summarized/omitted) or >1.4x (hallucinated bloat)
      if (ratio < 0.12 || ratio > 1.4) return false;
    } else {
      if (ratio < 0.25 || ratio > 2.5) return false;
    }
  }

  return true;
}

async function translateBlocksOnce(
  env: Env,
  targetLang: string,
  blocks: Array<{ locator_id: string; text: string }>,
  articleTitle: string,
  articleContext: string,
  strictSingleRetry: boolean = false
): Promise<Map<string, string>> {
  const systemInstruction = buildBlockTranslationSystemInstruction({
    targetLang,
    articleTitle,
    articleContext,
    strictSingleRetry,
  });
  const userPrompt = buildBlockTranslationUserPrompt(blocks);

  const raw = await callVertexGemini(
    env,
    systemInstruction,
    userPrompt,
    "application/json",
    BLOCK_TRANSLATION_SCHEMA,
    "MINIMAL"
  );
  const parsed = JSON.parse(stripJsonCodeFences(raw)) as {
    translations?: Array<{ locator_id: string; translated_text: string }>;
  };

  const result = new Map<string, string>();
  const validIds = new Set(blocks.map((b) => b.locator_id));
  for (const item of parsed.translations || []) {
    if (item.locator_id && validIds.has(item.locator_id) && item.translated_text?.trim()) {
      result.set(item.locator_id, item.translated_text.trim());
    }
  }
  return result;
}

export async function handleLiveBlockTranslation(request: Request, env: Env): Promise<Response> {
  try {
    const body = (await request.json()) as {
      target_lang?: string;
      article_title?: string;
      article_context?: string;
      blocks?: Array<{ locator_id: string; text: string }>;
    };
    const targetLang = body.target_lang || "zh-Hans";
    const articleTitle = (body.article_title || "").trim();
    const articleContext = (body.article_context || "").trim();
    const blocks = (body.blocks || []).slice(0, 12).filter((b) => b.locator_id && b.text?.trim());
    if (blocks.length === 0) {
      return Response.json({
        target_lang: targetLang,
        provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
        validated_count: 0,
        retried_count: 0,
        blocks: [],
      });
    }

    const batchMap = await translateBlocksOnce(env, targetLang, blocks, articleTitle, articleContext, false);
    const verified = new Map<string, string>();
    const failedBlocks: Array<{ locator_id: string; text: string }> = [];

    for (const b of blocks) {
      const candidate = batchMap.get(b.locator_id) || "";
      if (isTranslationQualityValid(b.text, candidate, targetLang)) {
        verified.set(b.locator_id, candidate);
      } else {
        failedBlocks.push(b);
      }
    }

    // Batch-split fallback: retry failed/missing paragraphs individually (up to 4)
    let retriedCount = 0;
    if (failedBlocks.length > 0) {
      const retryTargets = failedBlocks.slice(0, 4);
      retriedCount = retryTargets.length;
      const retryResults = await Promise.all(
        retryTargets.map(async (block) => {
          try {
            const singleMap = await translateBlocksOnce(
              env,
              targetLang,
              [block],
              articleTitle,
              articleContext,
              true
            );
            const candidate = singleMap.get(block.locator_id) || "";
            if (isTranslationQualityValid(block.text, candidate, targetLang)) {
              return { locator_id: block.locator_id, translated_text: candidate };
            }
          } catch {
            // Leave out invalid translation rather than returning garbage
          }
          return null;
        })
      );
      for (const r of retryResults) {
        if (r) {
          verified.set(r.locator_id, r.translated_text);
        }
      }
    }

    const orderedOutput = blocks
      .filter((b) => verified.has(b.locator_id))
      .map((b) => ({
        locator_id: b.locator_id,
        translated_text: verified.get(b.locator_id)!,
      }));

    return Response.json({
      target_lang: targetLang,
      provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
      validated_count: orderedOutput.length,
      retried_count: retriedCount,
      blocks: orderedOutput,
    });
  } catch (err) {
    return Response.json(
      { code: "TRANSLATION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

export function extractInlineLocatorCitations(
  markdown: string,
  blockTextById: Map<string, string>
): { cleanedMarkdown: string; citations: Array<{ locator_id: string; quoted_text: string }> } {
  const citations: Array<{ locator_id: string; quoted_text: string }> = [];
  const seen = new Set<string>();
  const cleanedMarkdown = markdown
    .replace(/\[\[([A-Za-z0-9_:-]+)\]\]/g, (_match, rawId: string) => {
      const id = rawId.trim();
      const text = blockTextById.get(id);
      if (text && !seen.has(id) && citations.length < 3) {
        seen.add(id);
        citations.push({ locator_id: id, quoted_text: text.slice(0, 140) });
      }
      return "";
    })
    .replace(/[ \t]{2,}/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();

  return { cleanedMarkdown, citations };
}

export async function handleLiveCoReaderAsk(
  request: Request,
  env: Env,
  forceSummaryMode: boolean = false
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      article_title?: string;
      question?: string;
      mode?: "qa" | "summary";
      allow_external_context?: boolean;
      response_language?: string;
      history?: Array<{ role?: string; content?: string; text?: string }>;
      blocks?: Array<{ locator_id: string; plain_text?: string; text?: string }>;
    };
    const isSummaryMode = forceSummaryMode || body.mode === "summary";
    const question =
      (body.question || "").trim() ||
      (isSummaryMode ? "Summarize this article into an executive brief with key takeaways and follow-up questions." : "");
    const responseLanguage = (body.response_language || "").trim();
    const blocks = (body.blocks || [])
      .filter((b) => (b.plain_text || b.text || "").trim().length > 0)
      .slice(0, 30);
    const history = (body.history || [])
      .slice(-12)
      .map((turn) => ({
        role: turn.role === "assistant" ? "assistant" : "user",
        content: (turn.content || turn.text || "").trim().slice(0, 1200),
      }))
      .filter((turn) => turn.content.length > 0);
    if (!question) {
      return Response.json({ code: "INVALID_REQUEST", message: "question is required" }, { status: 400 });
    }

    const validIds = new Set(blocks.map((b) => b.locator_id));
    const blockTextById = new Map<string, string>(
      blocks.map((b) => [b.locator_id, (b.plain_text || b.text || "").trim()])
    );
    const languageDirective = responseLanguage
      ? `Always respond in ${responseLanguage}. `
      : "Always respond in the exact language of the reader's question. ";
    const historyDirective =
      history.length > 0
        ? "Use conversation_history to maintain natural multi-turn follow-up context. "
        : "";

    const serializedBlocks = blocks.map((b) => ({
      locator_id: b.locator_id,
      text: (b.plain_text || b.text || "").slice(0, 700),
    }));
    const userPrompt =
      `Article Title: ${body.article_title || "(Untitled)"}\n` +
      (history.length > 0 ? `<conversation_history>\n${JSON.stringify(history)}\n</conversation_history>\n` : "") +
      `<article_blocks>\n${JSON.stringify(serializedBlocks)}\n</article_blocks>\n` +
      `Reader Question: ${question}`;

    // Summary mode: dedicated systemInstruction, JSON output, NO Google Search (low latency & cost)
    if (isSummaryMode) {
      const summaryInstruction = buildSummarySystemInstruction(languageDirective);
      const raw = await callVertexGemini(env, summaryInstruction, userPrompt, "application/json", undefined, "LOW");
      const parsed = JSON.parse(stripJsonCodeFences(raw)) as {
        answer_markdown?: string;
        citations?: Array<{ locator_id: string; quoted_text?: string }>;
      };
      const groundedCitations = (parsed.citations || []).filter((c) => validIds.has(c.locator_id));
      return Response.json({
        provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
        mode: "summary",
        answer_markdown: parsed.answer_markdown || "",
        citations: groundedCitations,
        grounding_used: false,
        grounding_sources: [],
      });
    }

    // Folio Q&A mode: enable Vertex AI Grounding with Google Search (unless explicitly disabled)
    const allowSearch = body.allow_external_context !== false;
    if (allowSearch) {
      try {
        const qaMarkdownInstruction = buildFolioQaSystemInstruction(languageDirective, historyDirective, false);
        const grounded = await callVertexGeminiDetailed(env, qaMarkdownInstruction, userPrompt, {
          thinkingLevel: "LOW",
          temperature: 0.25,
          enableGoogleSearch: true,
        });
        const { cleanedMarkdown, citations } = extractInlineLocatorCitations(grounded.text, blockTextById);
        return Response.json({
          provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
          mode: "qa",
          answer_markdown: cleanedMarkdown,
          citations,
          grounding_used: grounded.groundingUsed,
          grounding_queries: grounded.groundingQueries,
          grounding_sources: grounded.groundingSources,
        });
      } catch {
        // Graceful fallback without Google Search so Folio Q&A never fails
      }
    }

    const qaJsonInstruction = buildFolioQaSystemInstruction(languageDirective, historyDirective, true);
    const raw = await callVertexGemini(env, qaJsonInstruction, userPrompt, "application/json", undefined, "LOW");
    const parsed = JSON.parse(stripJsonCodeFences(raw)) as {
      answer_markdown?: string;
      citations?: Array<{ locator_id: string; quoted_text?: string }>;
    };
    const groundedCitations = (parsed.citations || []).filter((c) => validIds.has(c.locator_id));

    return Response.json({
      provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
      mode: "qa",
      answer_markdown: parsed.answer_markdown || "",
      citations: groundedCitations,
      grounding_used: false,
      grounding_sources: [],
    });
  } catch (err) {
    return Response.json(
      { code: "COREADER_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

async function handleSendTemplateEmail(request: Request, env: Env): Promise<Response> {
  if (!env.INTERNAL_WORKER_SECRET) {
    return Response.json({ code: "EMAIL_AUTH_NOT_CONFIGURED", message: "INTERNAL_WORKER_SECRET is required" }, { status: 503 });
  }
  const provided = request.headers.get("X-Worker-Secret") || "";
  if (provided !== env.INTERNAL_WORKER_SECRET) {
    return Response.json({ code: "UNAUTHORIZED", message: "Invalid worker secret" }, { status: 401 });
  }
  if (!env.EMAIL) {
    return Response.json({ code: "EMAIL_BINDING_MISSING", message: "Cloudflare EMAIL binding is not configured" }, { status: 503 });
  }

  try {
    const body = (await request.json()) as {
      to?: string;
      template?: EmailTemplateName;
      data?: Record<string, unknown>;
      from_address?: string;
      from_name?: string;
      reply_to?: string;
    };
    const to = (body.to || "").trim();
    const template = body.template;
    if (!to || !template) {
      return Response.json({ code: "INVALID_REQUEST", message: "to and template are required" }, { status: 400 });
    }

    let rendered;
    const rawData = body.data || {};
    switch (template) {
      case "welcome":
        rendered = renderEmailTemplate("welcome", rawData as EmailTemplatePayloads["welcome"]);
        break;
      case "verification_code":
        rendered = renderEmailTemplate("verification_code", rawData as EmailTemplatePayloads["verification_code"]);
        break;
      case "support_receipt":
        rendered = renderEmailTemplate("support_receipt", rawData as EmailTemplatePayloads["support_receipt"]);
        break;
      case "kindle_setup":
        rendered = renderEmailTemplate("kindle_setup", rawData as EmailTemplatePayloads["kindle_setup"]);
        break;
      case "reading_digest":
        rendered = renderEmailTemplate("reading_digest", rawData as EmailTemplatePayloads["reading_digest"]);
        break;
      default:
        return Response.json({ code: "UNKNOWN_TEMPLATE", message: `Unknown template: ${String(template)}` }, { status: 400 });
    }

    const fromAddress = (body.from_address || "noreply@getreaderpod.app").trim();
    const fromName = (body.from_name || "ReaderPod").trim();
    const replyTo = (body.reply_to || "support@getreaderpod.app").trim();

    await env.EMAIL.send({
      to,
      from: { email: fromAddress, name: fromName },
      replyTo,
      subject: rendered.subject,
      html: rendered.html,
      text: rendered.text,
    });

    return Response.json({
      status: "sent",
      to,
      from: fromAddress,
      template,
      subject: rendered.subject,
    });
  } catch (err) {
    return Response.json(
      { code: "EMAIL_SEND_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

async function runExaWebSearch(
  query: string,
  apiKey: string,
  maxResults: number
): Promise<SearchResultItem[]> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 12_000);

  try {
    const resp = await fetch("https://api.exa.ai/search", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        "x-api-key": apiKey,
      },
      body: JSON.stringify({
        query,
        numResults: maxResults,
        type: "auto",
        contents: {
          highlights: {
            numSentences: 2,
          },
        },
      }),
    });
    if (!resp.ok) return [];

    const data = (await resp.json()) as {
      results?: Array<{
        title?: string;
        url?: string;
        publishedDate?: string;
        highlights?: string[];
        text?: string;
      }>;
    };

    const items: SearchResultItem[] = [];
    const seen = new Set<string>();
    for (const r of data.results || []) {
      if (items.length >= maxResults) break;
      const rawUrl = (r.url || "").trim();
      if (!rawUrl || seen.has(rawUrl)) continue;
      try {
        const parsed = new URL(rawUrl);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") continue;
      } catch {
        continue;
      }
      const title = (r.title || "").replace(/\s+/g, " ").trim();
      if (!title) continue;
      seen.add(rawUrl);

      const snippetSource =
        (Array.isArray(r.highlights) && r.highlights.length > 0 ? r.highlights.join(" ") : r.text || "")
          .replace(/\s+/g, " ")
          .trim();
      const snippet = snippetSource.length > 280 ? `${snippetSource.slice(0, 277).trimEnd()}...` : snippetSource;

      let publishedAt: string | null = null;
      if (r.publishedDate) {
        const d = new Date(r.publishedDate);
        if (!Number.isNaN(d.getTime()) && d.getUTCFullYear() >= 1990 && d.getUTCFullYear() <= 2100) {
          publishedAt = d.toISOString();
        }
      }

      items.push({
        title,
        url: rawUrl,
        snippet,
        published_at: publishedAt,
        source: "exa_search",
      });
    }
    return items;
  } catch {
    return [];
  } finally {
    clearTimeout(timer);
  }
}

async function handleDiscoverySearch(request: Request, env: Env): Promise<Response> {
  try {
    const body = (await request.json()) as {
      query?: string;
      max_results?: number;
      include_blocklisted?: boolean;
      language_code?: string;
      country_code?: string;
    };
    const query = (body.query || "").trim();
    if (!query) {
      return Response.json({ code: "INVALID_REQUEST", message: "query is required" }, { status: 400 });
    }

    const maxResults = Math.min(Math.max(Math.floor(Number(body.max_results) || 8), 1), 10);
    const includeBlocklisted = body.include_blocklisted === true;
    const skippedProviders: string[] = [];
    const combined: SearchResultItem[] = [];
    const seenUrls = new Set<string>();
    let filteredBlocklistedCount = 0;

    const appendFiltered = (candidates: SearchResultItem[]): void => {
      for (const item of candidates) {
        if (combined.length >= maxResults) break;
        if (seenUrls.has(item.url)) continue;
        const blocked = isBlocklistedDomain(
          item.url,
          env.EXTRACTION_DOMAIN_BLOCKLIST,
          env.EXTRACTION_BLOCKLIST_EXTRA
        );
        if (blocked && !includeBlocklisted) {
          filteredBlocklistedCount += 1;
          continue;
        }
        seenUrls.add(item.url);
        combined.push(blocked ? { ...item, blocklisted: true } : item);
      }
    };

    let usedExa = false;
    let usedApify = false;

    const exaKey = (env.EXA_API_KEY || "").trim();
    if (!exaKey) {
      skippedProviders.push("exa_search");
    } else {
      const exaResults = await runExaWebSearch(query, exaKey, maxResults);
      if (exaResults.length > 0) {
        usedExa = true;
        appendFiltered(exaResults);
      }
    }

    const minSufficient = Math.min(3, maxResults);
    if (combined.length < minSufficient) {
      const apifyToken = (env.APIFY_API_TOKEN || "").trim();
      if (!apifyToken) {
        skippedProviders.push("apify_google_search");
      } else {
        const apifyResults = await runApifyGoogleSearch(query, env, {
          maxResults,
          languageCode: body.language_code,
          countryCode: body.country_code,
        });
        if (apifyResults.length > 0) {
          usedApify = true;
          appendFiltered(apifyResults);
        }
      }
    }

    const provider =
      usedExa && usedApify
        ? "exa_search+apify_google_search"
        : usedExa
          ? "exa_search"
          : usedApify
            ? "apify_google_search"
            : "none";

    return Response.json(
      {
        query,
        provider,
        results: combined,
        filtered_blocklisted_count: filteredBlocklistedCount,
        skipped_providers: skippedProviders,
      },
      {
        status: 200,
        headers: { "Cache-Control": "no-store" },
      }
    );
  } catch (err) {
    return Response.json(
      { code: "DISCOVERY_SEARCH_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

export class DjangoBackendContainer extends Container<Env> {
  defaultPort = 8000;
  sleepAfter = "10m";

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.envVars = {
      CLERK_ISSUER: env.CLERK_ISSUER ?? "",
      CLERK_JWKS_URL: env.CLERK_JWKS_URL ?? "",
      CLOUDFLARE_R2_BUCKET: env.CLOUDFLARE_R2_BUCKET ?? "readerpod-content",
      ...(env.DATABASE_URL ? { DATABASE_URL: env.DATABASE_URL } : {}),
      ...(env.POSTHOG_PROJECT_TOKEN ? { POSTHOG_PROJECT_TOKEN: env.POSTHOG_PROJECT_TOKEN } : {}),
      ...(env.POSTHOG_HOST ? { POSTHOG_HOST: env.POSTHOG_HOST } : {}),
      ...(env.CF_ACCOUNT_ID ? { CF_ACCOUNT_ID: env.CF_ACCOUNT_ID } : {}),
      ...(env.CF_AIG_GATEWAY_ID ? { CF_AIG_GATEWAY_ID: env.CF_AIG_GATEWAY_ID } : {}),
      ...(env.CF_AIG_TOKEN ? { CF_AIG_TOKEN: env.CF_AIG_TOKEN } : {}),
      ...(env.CF_AIG_BYOK_ALIAS ? { CF_AIG_BYOK_ALIAS: env.CF_AIG_BYOK_ALIAS } : {}),
      ...(env.CF_VERTEX_PROJECT_ID ? { CF_VERTEX_PROJECT_ID: env.CF_VERTEX_PROJECT_ID } : {}),
      ...(env.CF_VERTEX_REGION ? { CF_VERTEX_REGION: env.CF_VERTEX_REGION } : {}),
      ...(env.AI_GATEWAY_MODEL ? { CLOUDFLARE_AI_GATEWAY_MODEL: env.AI_GATEWAY_MODEL } : {}),
      ...(env.EXTRACTION_DOMAIN_BLOCKLIST
        ? { EXTRACTION_DOMAIN_BLOCKLIST: env.EXTRACTION_DOMAIN_BLOCKLIST }
        : {}),
      ...(env.EXTRACTION_BLOCKLIST_EXTRA
        ? { EXTRACTION_BLOCKLIST_EXTRA: env.EXTRACTION_BLOCKLIST_EXTRA }
        : {}),
      ...(env.PAYWALL_ALLOWLIST_DOMAINS
        ? { PAYWALL_ALLOWLIST_DOMAINS: env.PAYWALL_ALLOWLIST_DOMAINS }
        : {}),
    };
  }
}

export { RssIngestionWorkflow };

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        gateway: "cloudflare-worker",
        container_backend: "enabled",
        vertex_model: VERTEX_MODEL,
        domain: "getreaderpod.app",
        prompt_versions: {
          translation: TRANSLATION_PROMPT_VERSION,
          folio_summary: FOLIO_SUMMARY_PROMPT_VERSION,
          folio_qa: FOLIO_QA_PROMPT_VERSION,
        },
      });
    }
    if (url.pathname === "/v1/ops/canary") {
      return handleOpsCanary(request, env, ctx);
    }
    if (request.method === "GET" || request.method === "HEAD") {
      const publicPage = handlePublicSiteRoute(url.pathname);
      if (publicPage) {
        if (request.method === "HEAD") {
          return new Response(null, {
            status: publicPage.status,
            headers: publicPage.headers,
          });
        }
        return publicPage;
      }
    }
    if (request.method === "GET" && url.pathname === "/v1/email/preview") {
      const tpl = (url.searchParams.get("template") || "welcome") as EmailTemplateName;
      const samplePayloads: EmailTemplatePayloads = {
        welcome: { userName: "Alex", appUrl: "https://getreaderpod.app" },
        verification_code: { code: "482910", expiresMinutes: 10 },
        support_receipt: { ticketId: "RP-1042", topic: "Bilingual Reader", messagePreview: "Love the bilingual mode!" },
        kindle_setup: { kindleEmail: "reader@kindle.com" },
        reading_digest: {
          userName: "Alex",
          periodLabel: "Weekly Digest",
          items: [
            { title: "How to Think for Yourself", source: "paulgraham.com", url: "https://paulgraham.com/think.html", minutes: 16 },
          ],
        },
      };
      const payload = samplePayloads[tpl] || samplePayloads.welcome;
      const rendered = renderEmailTemplate(tpl in samplePayloads ? tpl : "welcome", payload as never);
      return new Response(rendered.html, {
        status: 200,
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }
    if (request.method === "POST" && url.pathname === "/v1/email/send-template") {
      return handleSendTemplateEmail(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks") {
      const auth = verifyOptionalEdgeAuth(request, env);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "translation");
      if (limited) return limited;
      return handleLiveBlockTranslation(request, env);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/ask" || url.pathname === "/v1/ai/coreader/ask")
    ) {
      const auth = verifyOptionalEdgeAuth(request, env);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      return handleLiveCoReaderAsk(request, env, false);
    }
    if (
      request.method === "POST" &&
      (url.pathname === "/v1/co-reader/co-reader/summary" || url.pathname === "/v1/ai/coreader/summary")
    ) {
      const auth = verifyOptionalEdgeAuth(request, env);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "coreader");
      if (limited) return limited;
      return handleLiveCoReaderAsk(request, env, true);
    }
    if (
      request.method === "GET" &&
      (url.pathname === "/v1/reader-audio/audio/voices" || url.pathname === "/v1/reader-audio/voices")
    ) {
      return handleListDynamicVoices(request);
    }
    if (request.method === "GET" && url.pathname === "/v1/authors/resolve") {
      return handleAuthorResolve(request, ctx, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/entities/resolve") {
      const auth = verifyOptionalEdgeAuth(request, env);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "entities");
      if (limited) return limited;
      return handleEntityResolve(request, env, callVertexGemini);
    }
    if (request.method === "POST" && url.pathname === "/v1/extract") {
      const auth = verifyOptionalEdgeAuth(request, env);
      if (!auth.ok) return auth.response;
      const limited = checkEdgeRateLimit(request, env, "extract");
      if (limited) return limited;
      return handleWebExtract(request, env, ctx);
    }
    if (request.method === "POST" && url.pathname === "/v1/discovery/search") {
      return handleDiscoverySearch(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/stt/transcribe") {
      const rewrittenUrl = new URL(request.url);
      rewrittenUrl.pathname = "/v1/reader-audio/audio/transcribe";
      const forwardedRequest = new Request(rewrittenUrl.toString(), request);
      const container = getContainer(env.DJANGO_BACKEND, "primary");
      return container.fetch(forwardedRequest);
    }
    // Route /v1/* and all backend paths to the Django Cloudflare Container
    const container = getContainer(env.DJANGO_BACKEND, "primary");
    return container.fetch(request);
  },

  async scheduled(
    controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    const scheduledDate = new Date(controller.scheduledTime || Date.now());
    const scheduledIso = scheduledDate.toISOString();
    const bucket = scheduledIso.slice(0, 16);
    await env.RSS_QUEUE.send({
      kind: "poll_due_feeds",
      triggeredAt: scheduledIso,
      idempotencyKey: `cron-rss-due-${bucket}`,
    });

    // Run L3 synthetic canary every 30 minutes (on :00 and :30 cron ticks)
    if (scheduledDate.getUTCMinutes() % 30 === 0) {
      try {
        await runScheduledSyntheticCanary(controller, env, ctx);
      } catch {
        // Canary failures are reported via PostHog; never fail RSS polling cron
      }
    }
  },

  async queue(
    batch: MessageBatch<IngestionQueueMessage>,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    await handleIngestionQueue(batch, env, ctx);
  },
};
