import { generateText, Output, streamText } from "ai";
import { z } from "zod";
import { createReaderPodLanguageModel, type ReaderPodAIEnv } from "./provider";
import type { EdgeLiveAdmissionHandle } from "../cost-budget-guard";

export const TranslatedBlockSchema = z.object({
  locator_id: z.string().min(1).max(160),
  translated_text: z.string().min(1),
});

export type TranslatedBlockOutput = z.infer<typeof TranslatedBlockSchema>;

const TRANSLATION_PROVIDER_OPTIONS = {
  cloudflareAiGateway: {
    reasoningEffort: "low",
  },
} as const;

function translationArrayOutput(maxItems: number) {
  return Output.array({
    name: "block_translations",
    description:
      "Faithful translations for every requested article block in the exact same sequential order as input, keyed by the exact input locator_id",
    element: TranslatedBlockSchema,
    minItems: 1,
    maxItems,
  });
}

export const TRANSLATION_STREAM_TIMEOUT_MS = 20_000;
export const TRANSLATION_SINGLE_RETRY_TIMEOUT_MS = 12_000;
export const TRANSLATION_FIRST_ELEMENT_STALL_MS = 9_000;
export const TRANSLATION_INTER_ELEMENT_STALL_MS = 10_000;
export const TRANSLATION_STREAM_MAX_ATTEMPTS = 2;
export const TRANSLATION_SINGLE_RETRY_MAX_ATTEMPTS = 1;

export interface TranslationStreamTimingOptions {
  firstElementStallMs?: number;
  interElementStallMs?: number;
  streamTimeoutMs?: number;
  singleRetryTimeoutMs?: number;
}

export async function generateBlockTranslationsStructured(params: {
  env: ReaderPodAIEnv;
  instructions: string;
  userPrompt: string;
  blockCount: number;
  preAdmission?: EdgeLiveAdmissionHandle;
  timeoutMs?: number;
  maxAttempts?: number;
  abortSignal?: AbortSignal;
}): Promise<TranslatedBlockOutput[]> {
  const timeoutMs = params.timeoutMs ?? TRANSLATION_STREAM_TIMEOUT_MS;
  const maxAttempts = params.maxAttempts ?? TRANSLATION_STREAM_MAX_ATTEMPTS;
  const result = await generateText({
    model: createReaderPodLanguageModel(params.env, {
      action: "translation:blocks_structured",
      trigger: "user_tap_translate",
      omitLogPayload: true,
      preAdmission: params.preAdmission,
      requestTimeoutMs: timeoutMs,
      maxAttempts,
    }),
    instructions: params.instructions,
    prompt: params.userPrompt,
    temperature: 0.1,
    maxRetries: 0,
    timeout: timeoutMs,
    providerOptions: TRANSLATION_PROVIDER_OPTIONS,
    abortSignal: params.abortSignal,
    output: translationArrayOutput(Math.max(1, params.blockCount)),
  });
  if (result.finishReason !== "stop") {
    throw new Error(`AI SDK structured translation finished with provider reason ${result.finishReason || "unknown"}`);
  }
  return result.output;
}

export function streamBlockTranslationsStructured(params: {
  env: ReaderPodAIEnv;
  instructions: string;
  userPrompt: string;
  blockCount: number;
  preAdmission?: EdgeLiveAdmissionHandle;
  abortSignal?: AbortSignal;
  timeoutMs?: number;
  maxAttempts?: number;
}) {
  const timeoutMs = params.timeoutMs ?? TRANSLATION_STREAM_TIMEOUT_MS;
  const maxAttempts = params.maxAttempts ?? TRANSLATION_STREAM_MAX_ATTEMPTS;
  return streamText({
    model: createReaderPodLanguageModel(params.env, {
      action: "translation:blocks_structured_stream",
      trigger: "user_tap_translate",
      omitLogPayload: true,
      preAdmission: params.preAdmission,
      requestTimeoutMs: timeoutMs,
      maxAttempts,
    }),
    instructions: params.instructions,
    prompt: params.userPrompt,
    temperature: 0.1,
    maxRetries: 0,
    streamRetries: 0,
    timeout: timeoutMs,
    providerOptions: TRANSLATION_PROVIDER_OPTIONS,
    abortSignal: params.abortSignal,
    output: translationArrayOutput(Math.max(1, params.blockCount)),
  });
}
