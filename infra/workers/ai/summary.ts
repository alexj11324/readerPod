import { generateText, Output, streamText } from "ai";
import {
  admitReaderPodAIRequest,
  createReaderPodLanguageModel,
  normalizeAIGatewayModelId,
  type ReaderPodAIEnv,
} from "./provider";
import {
  ArticleSummarySchema,
  isCompleteSummaryMarkdown,
  summaryBulletsToMarkdown,
  visibleSummaryMarkdownFromPartial,
} from "./schemas";
import { scheduleR2Write } from "../r2-cache";

export interface AISummaryEnv extends ReaderPodAIEnv {
  CONTENT_BUCKET?: R2Bucket;
  AI_GATEWAY_MODEL?: string;
}

export interface AISummaryResult {
  answerMarkdown: string;
  providerModel: string;
}

const SUMMARY_PROVIDER_OPTIONS = {
  cloudflareAiGateway: {
    reasoningEffort: "low",
  },
} as const;

function sseLine(payload: Record<string, unknown>): string {
  return `data: ${JSON.stringify(payload)}\n\n`;
}

function summaryModelId(env: AISummaryEnv): string {
  return normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);
}


export function handleCachedAISummarySseReplay(params: {
  providerModel?: string;
  answerMarkdown: string;
  citations?: Array<{ locator_id: string; quoted_text?: string }>;
  validIds: Set<string>;
  resolveBlockId?: (locatorId: string) => string;
}): Response {
  const encoder = new TextEncoder();
  const citations = (params.citations || [])
    .map((citation) => ({
      ...citation,
      locator_id: params.resolveBlockId ? params.resolveBlockId(citation.locator_id) : citation.locator_id,
    }))
    .filter((citation) => params.validIds.has(citation.locator_id));
  const body =
    sseLine({
      type: "delta",
      delta: params.answerMarkdown,
      markdown: params.answerMarkdown,
    }) +
    sseLine({
      type: "done",
      mode: "summary",
      provider_model: params.providerModel,
      answer_markdown: params.answerMarkdown,
      citations,
      grounding_used: false,
      grounding_sources: [],
      cached: true,
    });

  return new Response(encoder.encode(body), {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      "X-Accel-Buffering": "no",
      "X-ReaderPod-Cache": "HIT",
      "X-ReaderPod-Cost-MicroUSD": "0",
    },
  });
}

// A provider can return syntactically complete bullets even when it reports
// truncation or ends the stream without a completion frame.
function requireCompleteSummary(finishReason: string): void {
  if (finishReason !== "stop") {
    throw new Error("Summary generation ended before completion");
  }
}

function completedSummaryText(bullets: readonly string[]): string {
  const markdown = summaryBulletsToMarkdown(bullets);
  if (!isCompleteSummaryMarkdown(markdown)) {
    throw new Error("Summary did not contain four or five visible takeaways");
  }
  return markdown;
}

export async function generateArticleSummary(
  env: AISummaryEnv,
  params: {
    systemInstruction: string;
    userPrompt: string;
  }
): Promise<AISummaryResult> {
  const result = await generateText({
    model: createReaderPodLanguageModel(env, {
      action: "folio:summary_structured",
      trigger: "user_tap_summary",
    }),
    instructions: params.systemInstruction,
    prompt: params.userPrompt,
    temperature: 0.15,
    maxRetries: 0,
    timeout: 45_000,
    providerOptions: SUMMARY_PROVIDER_OPTIONS,
    output: Output.object({
      name: "article_summary",
      description: "Clean plain-prose article summary bullets without citations or control markers",
      schema: ArticleSummarySchema,
    }),
  });

  requireCompleteSummary(result.finishReason);
  return {
    answerMarkdown: completedSummaryText(result.output.bullets),
    providerModel: summaryModelId(env),
  };
}

export function handleAISummarySseStream(params: {
  env: AISummaryEnv;
  ctx?: Pick<ExecutionContext, "waitUntil">;
  systemInstruction: string;
  userPrompt: string;
  summaryCacheKey?: string | null;
}): Response {
  const { env, ctx, systemInstruction, userPrompt, summaryCacheKey } = params;
  const encoder = new TextEncoder();
  const providerModel = summaryModelId(env);
  const admission = admitReaderPodAIRequest(
    env,
    {
      action: "folio:summary_structured_stream",
      trigger: "user_tap_summary",
    },
    systemInstruction.length + userPrompt.length
  );
  const upstreamAbort = new AbortController();
  let closed = false;

  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const safeEnqueue = (chunk: string) => {
        if (closed) return;
        try {
          controller.enqueue(encoder.encode(chunk));
        } catch {
          closed = true;
        }
      };
      const safeClose = () => {
        if (closed) return;
        closed = true;
        try {
          controller.close();
        } catch {
          // Stream already closed by consumer
        }
      };

      let emittedMarkdown = "";
      const emitMarkdown = (markdown: string, force: boolean) => {
        if (closed || !markdown || markdown === emittedMarkdown) return;
        let delta = "";
        if (markdown.startsWith(emittedMarkdown)) {
          delta = markdown.slice(emittedMarkdown.length);
        } else if (!emittedMarkdown || force) {
          delta = markdown;
        }
        emittedMarkdown = markdown;
        safeEnqueue(
          sseLine({
            type: "delta",
            delta,
            markdown,
          })
        );
      };

      try {
        const result = streamText({
          model: createReaderPodLanguageModel(env, {
            action: "folio:summary_structured_stream",
            trigger: "user_tap_summary",
            preAdmission: admission,
          }),
          instructions: systemInstruction,
          prompt: userPrompt,
          temperature: 0.15,
          maxRetries: 0,
          streamRetries: 0,
          timeout: 45_000,
          providerOptions: SUMMARY_PROVIDER_OPTIONS,
          abortSignal: upstreamAbort.signal,
          output: Output.object({
            name: "article_summary",
            description: "Clean plain-prose article summary bullets without citations or control markers",
            schema: ArticleSummarySchema,
          }),
        });

        for await (const partial of result.partialOutputStream) {
          if (closed) break;
          emitMarkdown(visibleSummaryMarkdownFromPartial(partial), false);
        }

        if (!closed) {
          requireCompleteSummary(await result.finishReason);
          const output = await result.output;
          if (closed) return;
          const answerMarkdown = completedSummaryText(output.bullets);

          emitMarkdown(answerMarkdown, true);

          if (summaryCacheKey && env.CONTENT_BUCKET) {
            await scheduleR2Write(
              ctx,
              env.CONTENT_BUCKET.put(
                summaryCacheKey,
                JSON.stringify({
                  provider_model: providerModel,
                  answer_markdown: answerMarkdown,
                  citations: [],
                  cached_at: new Date().toISOString(),
                }),
                { httpMetadata: { contentType: "application/json; charset=utf-8" } }
              )
            );
          }

          safeEnqueue(
            sseLine({
              type: "done",
              provider_model: providerModel,
              mode: "summary",
              answer_markdown: answerMarkdown,
              citations: [],
              grounding_used: false,
              grounding_queries: [],
              grounding_sources: [],
              suggested_follow_ups: [],
              cached: false,
              ai_sdk_structured: true,
            })
          );
        }
      } catch (err) {
        if (!closed) {
          safeEnqueue(
            sseLine({
              type: "error",
              message: err instanceof Error ? err.message : String(err),
            })
          );
        }
      } finally {
        admission.guard.reconcile(admission.reservation.reservationId, {
          succeeded: false,
          cancelled: true,
          reason: "summary_stream_closed_before_upstream",
        });
        safeClose();
      }
    },
    cancel() {
      closed = true;
      upstreamAbort.abort();
      admission.guard.reconcile(admission.reservation.reservationId, {
        succeeded: false,
        cancelled: true,
        reason: "summary_stream_cancelled",
      });
    },
  });

  return new Response(stream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      "X-Accel-Buffering": "no",
      "X-ReaderPod-Cache": "MISS",
    },
  });
}
