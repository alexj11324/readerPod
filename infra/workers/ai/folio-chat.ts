import {
  createUIMessageStream,
  createUIMessageStreamResponse,
  generateText,
  Output,
  streamText,
  type ModelMessage,
  type UIMessage,
} from "ai";
import {
  admitReaderPodAIRequest,
  createReaderPodLanguageModel,
  normalizeAIGatewayModelId,
  type ReaderPodAIEnv,
} from "./provider";
import {
  FolioChatResponseSchema,
  visibleChatAnswerFromPartial,
  type FolioChatResponseOutput,
} from "./schemas";
import type { EdgeLiveAdmissionHandle } from "../cost-budget-guard";

export interface FolioChatCitation {
  locator_id: string;
  quoted_text: string;
}

export interface NormalizedFolioChatOutput {
  answerMarkdown: string;
  citations: FolioChatCitation[];
  suggestedFollowUps: string[];
}

export interface FolioGroundingMetadata {
  grounding_used: false;
  grounding_queries: [];
  grounding_sources: [];
}

/**
 * Truthful web-grounding metadata for migrated Cloudflare AI Gateway `/compat` Folio Q&A (`ADR-0107 §7`).
 *
 * `@ai-sdk/openai-compatible` with `Output.object` (`response_format: json_schema`) intentionally does not
 * enable Vertex Google Web Search tool grounding (unsupported by the `/compat` provider option schema and
 * incompatible with strict JSON-schema enforcement). Until a cost-governed external search provider is
 * verified, migrated Q&A answers from canonical `<article_blocks>` plus bounded general knowledge, emits
 * zero `source-url` UI stream parts, and reports `grounding_used: false` with empty grounding arrays.
 */
export function folioChatGroundingMetadata(): FolioGroundingMetadata {
  return {
    grounding_used: false,
    grounding_queries: [],
    grounding_sources: [],
  };
}

export interface FolioChatGenerationParams {
  env: ReaderPodAIEnv;
  instructions: string;
  messages: ModelMessage[];
  blockTextById: Map<string, string>;
  resolveBlockId?: (locatorId: string) => string;
  preAdmission?: EdgeLiveAdmissionHandle;
  abortSignal?: AbortSignal;
  omitLogPayload?: boolean;
}

export type FolioChatStreamEvent =
  | { type: "answer"; markdown: string; delta: string }
  | { type: "final"; output: NormalizedFolioChatOutput };

const CHAT_PROVIDER_OPTIONS = {
  cloudflareAiGateway: {
    reasoningEffort: "low",
  },
} as const;

type FolioUIMessage = UIMessage<
  {
    provider_model: string;
    ai_sdk_structured: true;
    grounding_used: false;
  },
  {
    citations: FolioChatCitation[];
    "follow-ups": string[];
  }
>;

function sseLine(payload: Record<string, unknown>): string {
  return `data: ${JSON.stringify(payload)}\n\n`;
}

export function folioChatModelId(env: ReaderPodAIEnv): string {
  return normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);
}

function createChatModel(params: FolioChatGenerationParams, streaming: boolean) {
  return createReaderPodLanguageModel(params.env, {
    action: streaming ? "folio:qa_structured_stream" : "folio:qa_structured",
    trigger: "user_tap_folio",
    preAdmission: params.preAdmission,
    omitLogPayload: params.omitLogPayload,
  });
}

function linkedAbortSignal(signal?: AbortSignal): { signal?: AbortSignal; abort: () => void } {
  const controller = new AbortController();
  const abort = () => {
    if (!controller.signal.aborted) controller.abort();
  };
  if (signal) {
    if (signal.aborted) {
      abort();
    } else {
      signal.addEventListener("abort", abort, { once: true });
    }
  }
  return { signal: controller.signal, abort };
}

export function normalizeFolioChatOutput(
  output: FolioChatResponseOutput,
  blockTextById: Map<string, string>,
  resolveBlockId: (locatorId: string) => string = (locatorId) => locatorId
): NormalizedFolioChatOutput {
  const answerMarkdown = output.answerMarkdown.trim();
  if (!answerMarkdown) {
    throw new Error("AI SDK structured Folio answer returned empty answerMarkdown");
  }

  const citations: FolioChatCitation[] = [];
  const seenIds = new Set<string>();
  for (const rawId of output.citedBlockIds) {
    const locatorId = resolveBlockId(rawId.trim());
    if (!locatorId || seenIds.has(locatorId) || citations.length >= 3) continue;
    const blockText = blockTextById.get(locatorId);
    if (!blockText) continue;
    seenIds.add(locatorId);
    citations.push({
      locator_id: locatorId,
      quoted_text: blockText.replace(/\s+/g, " ").trim().slice(0, 140),
    });
  }

  const followUps: string[] = [];
  const seenFollowUps = new Set<string>();
  for (const raw of output.suggestedFollowUps) {
    const text = raw.replace(/\s+/g, " ").trim();
    const key = text.toLowerCase();
    if (text.length < 4 || seenFollowUps.has(key) || followUps.length >= 3) continue;
    seenFollowUps.add(key);
    followUps.push(text);
  }

  return {
    answerMarkdown,
    citations,
    suggestedFollowUps: followUps,
  };
}

export async function generateFolioChatStructured(
  params: FolioChatGenerationParams
): Promise<NormalizedFolioChatOutput> {
  const result = await generateText({
    model: createChatModel(params, false),
    instructions: params.instructions,
    messages: params.messages,
    temperature: 0.2,
    maxRetries: 0,
    timeout: 45_000,
    providerOptions: CHAT_PROVIDER_OPTIONS,
    output: Output.object({
      name: "folio_chat_response",
      description: "Clean grounded Folio answer with server-verifiable article block IDs and follow-up questions",
      schema: FolioChatResponseSchema,
    }),
  });
  if (result.finishReason !== "stop") {
    throw new Error("Folio answer ended before completion");
  }
  return normalizeFolioChatOutput(result.output, params.blockTextById, params.resolveBlockId);
}

export async function* streamFolioChatEvents(
  params: FolioChatGenerationParams
): AsyncGenerator<FolioChatStreamEvent> {
  const linked = linkedAbortSignal(params.abortSignal);
  let finished = false;
  try {
    const result = streamText({
      model: createChatModel(params, true),
      instructions: params.instructions,
      messages: params.messages,
      temperature: 0.2,
      maxRetries: 0,
      streamRetries: 0,
      timeout: 45_000,
      providerOptions: CHAT_PROVIDER_OPTIONS,
      abortSignal: linked.signal,
      output: Output.object({
        name: "folio_chat_response",
        description: "Clean grounded Folio answer with server-verifiable article block IDs and follow-up questions",
        schema: FolioChatResponseSchema,
      }),
    });

    let emittedMarkdown = "";
    const nextAnswerEvent = (markdown: string): FolioChatStreamEvent | null => {
      if (!markdown || markdown === emittedMarkdown) return null;
      let delta = "";
      if (markdown.startsWith(emittedMarkdown)) {
        delta = markdown.slice(emittedMarkdown.length);
      } else if (!emittedMarkdown) {
        delta = markdown;
      }
      emittedMarkdown = markdown;
      return delta ? { type: "answer", markdown, delta } : null;
    };

    for await (const partial of result.partialOutputStream) {
      const event = nextAnswerEvent(visibleChatAnswerFromPartial(partial));
      if (event) yield event;
    }

    const finishReason = await result.finishReason;
    if (finishReason !== "stop") {
      throw new Error(`AI SDK structured Folio answer finished with provider reason ${finishReason || "unknown"}`);
    }

    const output = normalizeFolioChatOutput(
      await result.output,
      params.blockTextById,
      params.resolveBlockId
    );
    const finalAnswerEvent = nextAnswerEvent(output.answerMarkdown);
    if (finalAnswerEvent) yield finalAnswerEvent;
    finished = true;
    yield { type: "final", output };
  } finally {
    if (!finished) linked.abort();
  }
}

export function handleAIFolioChatUIMessageStream(params: FolioChatGenerationParams): Response {
  const promptChars = params.instructions.length + params.messages.reduce((sum, message) => {
    return sum + (typeof message.content === "string" ? message.content.length : JSON.stringify(message.content).length);
  }, 0);
  const admission = admitReaderPodAIRequest(
    params.env,
    {
      action: "folio:qa_structured_stream",
      trigger: "user_tap_folio",
    },
    promptChars
  );
  const upstreamAbort = new AbortController();
  const providerModel = folioChatModelId(params.env);

  const stream = createUIMessageStream<FolioUIMessage>({
    async execute({ writer }) {
      writer.write({ type: "start" });
      const textId = "folio-answer";
      let textStarted = false;
      const ensureTextStart = () => {
        if (textStarted) return;
        writer.write({ type: "text-start", id: textId });
        textStarted = true;
      };

      for await (const event of streamFolioChatEvents({
        ...params,
        preAdmission: admission,
        abortSignal: upstreamAbort.signal,
      })) {
        if (event.type === "answer") {
          ensureTextStart();
          if (event.delta) {
            writer.write({ type: "text-delta", id: textId, delta: event.delta });
          }
          continue;
        }

        ensureTextStart();
        writer.write({ type: "text-end", id: textId });
        writer.write({ type: "data-citations", data: event.output.citations });
        writer.write({ type: "data-follow-ups", data: event.output.suggestedFollowUps });
        writer.write({
          type: "finish",
          finishReason: "stop",
          messageMetadata: {
            provider_model: providerModel,
            ai_sdk_structured: true,
            grounding_used: false,
          },
        });
        writer.setOutcome({ status: "completed" });
      }
    },
    onError: () => "Folio AI provider request failed",
    onEnd: ({ isCancelled }) => {
      if (isCancelled) upstreamAbort.abort();
      admission.guard.reconcile(admission.reservation.reservationId, {
        succeeded: false,
        cancelled: true,
        reason: isCancelled ? "folio_ui_stream_cancelled" : "folio_ui_stream_closed_before_upstream",
      });
    },
  });

  return createUIMessageStreamResponse({ stream });
}

export function handleAIFolioChatLegacySseStream(params: FolioChatGenerationParams): Response {
  const { env } = params;
  const encoder = new TextEncoder();
  const providerModel = folioChatModelId(env);
  const promptChars = params.instructions.length + params.messages.reduce((sum, message) => {
    return sum + (typeof message.content === "string" ? message.content.length : JSON.stringify(message.content).length);
  }, 0);
  const admission = admitReaderPodAIRequest(
    env,
    {
      action: "folio:qa_structured_stream",
      trigger: "user_tap_folio",
    },
    promptChars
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

      try {
        for await (const event of streamFolioChatEvents({
          ...params,
          preAdmission: admission,
          abortSignal: upstreamAbort.signal,
        })) {
          if (closed) break;
          if (event.type === "answer") continue;

          safeEnqueue(
            sseLine({
              type: "delta",
              delta: event.output.answerMarkdown,
              markdown: event.output.answerMarkdown,
            })
          );
          safeEnqueue(
            sseLine({
              type: "done",
              provider_model: providerModel,
              mode: "qa",
              answer_markdown: event.output.answerMarkdown,
              citations: event.output.citations,
              ...folioChatGroundingMetadata(),
              suggested_follow_ups: event.output.suggestedFollowUps,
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
          reason: "folio_sse_stream_closed_before_upstream",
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
        reason: "folio_sse_stream_cancelled",
      });
    },
  });

  return new Response(stream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      "X-Accel-Buffering": "no",
    },
  });
}
