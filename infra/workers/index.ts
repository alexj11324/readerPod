import { Container, getContainer } from "@cloudflare/containers";
import {
  handleIngestionQueue,
  RssIngestionWorkflow,
  type IngestionEnv,
  type IngestionQueueMessage,
} from "../workflows/rss-ingestion";

export interface Env extends IngestionEnv {
  DJANGO_BACKEND: DurableObjectNamespace<DjangoBackendContainer>;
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
}

const VERTEX_MODEL = "gemini-3.8-flash";

async function callVertexGemini(
  env: Env,
  systemInstruction: string,
  userPrompt: string,
  responseMimeType: string = "application/json"
): Promise<string> {
  const accountId = env.CF_ACCOUNT_ID || "d8f6630c7869111a5139bc5ed4d24ace";
  const gatewayId = env.CF_AIG_GATEWAY_ID || "readerpod-ai-gateway";
  const projectId = env.CF_VERTEX_PROJECT_ID || "crucial-robot-487704-q4";
  const region = env.CF_VERTEX_REGION || "global";
  const token = env.CF_AIG_TOKEN || "";
  if (!token) {
    throw new Error("CF_AIG_TOKEN is not configured");
  }

  const endpoint = `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/google-vertex-ai/v1/projects/${projectId}/locations/${region}/publishers/google/models/${VERTEX_MODEL}:generateContent`;
  const resp = await fetch(endpoint, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "cf-aig-authorization": `Bearer ${token}`,
    },
    body: JSON.stringify({
      systemInstruction: { parts: [{ text: systemInstruction }] },
      contents: [{ role: "user", parts: [{ text: userPrompt }] }],
      generationConfig: {
        temperature: 0.2,
        responseMimeType,
      },
    }),
  });

  if (!resp.ok) {
    const errText = await resp.text();
    throw new Error(`Vertex AI HTTP ${resp.status}: ${errText.slice(0, 300)}`);
  }

  const data = (await resp.json()) as {
    candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
  };
  const text = data.candidates?.[0]?.content?.parts?.map((p) => p.text ?? "").join("").trim();
  if (!text) {
    throw new Error("Vertex AI returned empty text");
  }
  return text;
}

async function handleLiveBlockTranslation(request: Request, env: Env): Promise<Response> {
  try {
    const body = (await request.json()) as {
      target_lang?: string;
      blocks?: Array<{ locator_id: string; text: string }>;
    };
    const targetLang = body.target_lang || "zh-Hans";
    const blocks = (body.blocks || []).slice(0, 30).filter((b) => b.locator_id && b.text?.trim());
    if (blocks.length === 0) {
      return Response.json({ target_lang: targetLang, provider_model: `google-vertex-ai/${VERTEX_MODEL}`, blocks: [] });
    }

    const systemInstruction =
      `You are a faithful editorial translator. Translate each input paragraph into ${targetLang}. ` +
      `Preserve meaning, tone, terminology, and nuance without summarizing or omitting sentences. ` +
      `Return ONLY valid JSON of the form {"translations":[{"locator_id":"...","translated_text":"..."}]}.`;
    const userPrompt = JSON.stringify({
      target_lang: targetLang,
      blocks: blocks.map((b) => ({ locator_id: b.locator_id, text: b.text.slice(0, 2400) })),
    });

    const raw = await callVertexGemini(env, systemInstruction, userPrompt, "application/json");
    const parsed = JSON.parse(raw) as {
      translations?: Array<{ locator_id: string; translated_text: string }>;
    };
    return Response.json({
      target_lang: targetLang,
      provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
      blocks: parsed.translations || [],
    });
  } catch (err) {
    return Response.json(
      { code: "TRANSLATION_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}

async function handleLiveCoReaderAsk(request: Request, env: Env): Promise<Response> {
  try {
    const body = (await request.json()) as {
      article_title?: string;
      question?: string;
      blocks?: Array<{ locator_id: string; plain_text: string }>;
    };
    const question = (body.question || "").trim();
    const blocks = (body.blocks || []).slice(0, 40);
    if (!question) {
      return Response.json({ code: "INVALID_REQUEST", message: "question is required" }, { status: 400 });
    }

    const validIds = new Set(blocks.map((b) => b.locator_id));
    const systemInstruction =
      "You are ReaderPod AI Co-Reader. Answer the reader's question accurately and concisely in the same language as the question, " +
      "grounded strictly in the provided article blocks. Cite 1-3 supporting block locator_ids from the input. " +
      'Return ONLY valid JSON: {"answer_markdown":"...","citations":[{"locator_id":"...","quoted_text":"..."}]}.';
    const userPrompt = JSON.stringify({
      article_title: body.article_title || "",
      question,
      blocks: blocks.map((b) => ({ locator_id: b.locator_id, text: b.plain_text.slice(0, 1200) })),
    });

    const raw = await callVertexGemini(env, systemInstruction, userPrompt, "application/json");
    const parsed = JSON.parse(raw) as {
      answer_markdown?: string;
      citations?: Array<{ locator_id: string; quoted_text?: string }>;
    };
    const groundedCitations = (parsed.citations || []).filter((c) => validIds.has(c.locator_id));

    return Response.json({
      provider_model: `google-vertex-ai/${VERTEX_MODEL}`,
      answer_markdown: parsed.answer_markdown || "",
      citations: groundedCitations,
    });
  } catch (err) {
    return Response.json(
      { code: "COREADER_UPSTREAM_ERROR", message: err instanceof Error ? err.message : String(err) },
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
    };
  }
}

export { RssIngestionWorkflow };

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({
        status: "ok",
        gateway: "cloudflare-worker",
        container_backend: "enabled",
        vertex_model: VERTEX_MODEL,
      });
    }
    if (request.method === "POST" && url.pathname === "/v1/translations/blocks") {
      return handleLiveBlockTranslation(request, env);
    }
    if (request.method === "POST" && url.pathname === "/v1/co-reader/co-reader/ask") {
      return handleLiveCoReaderAsk(request, env);
    }
    // Route /v1/* and all backend paths to the Django Cloudflare Container
    const container = getContainer(env.DJANGO_BACKEND, "primary");
    return container.fetch(request);
  },

  async scheduled(controller: ScheduledController, env: Env): Promise<void> {
    const scheduledIso = new Date(controller.scheduledTime || Date.now()).toISOString();
    const bucket = scheduledIso.slice(0, 16);
    await env.RSS_QUEUE.send({
      kind: "poll_due_feeds",
      triggeredAt: scheduledIso,
      idempotencyKey: `cron-rss-due-${bucket}`,
    });
  },

  async queue(
    batch: MessageBatch<IngestionQueueMessage>,
    env: Env,
    ctx: ExecutionContext
  ): Promise<void> {
    await handleIngestionQueue(batch, env, ctx);
  },
};
