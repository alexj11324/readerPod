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
    description: "Faithful translations for every requested article block, keyed by the exact input locator_id",
    element: TranslatedBlockSchema,
    minItems: 1,
    maxItems,
  });
}

const TRANSLATION_TIMEOUT_MS = 45_000;

export async function generateBlockTranslationsStructured(params: {
  env: ReaderPodAIEnv;
  instructions: string;
  userPrompt: string;
  blockCount: number;
  preAdmission?: EdgeLiveAdmissionHandle;
}): Promise<TranslatedBlockOutput[]> {
  const result = await generateText({
    model: createReaderPodLanguageModel(params.env, {
      action: "translation:blocks_structured",
      trigger: "user_tap_translate",
      omitLogPayload: true,
      preAdmission: params.preAdmission,
      requestTimeoutMs: TRANSLATION_TIMEOUT_MS,
    }),
    instructions: params.instructions,
    prompt: params.userPrompt,
    temperature: 0.1,
    maxRetries: 0,
    timeout: TRANSLATION_TIMEOUT_MS,
    providerOptions: TRANSLATION_PROVIDER_OPTIONS,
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
}) {
  return streamText({
    model: createReaderPodLanguageModel(params.env, {
      action: "translation:blocks_structured_stream",
      trigger: "user_tap_translate",
      omitLogPayload: true,
      preAdmission: params.preAdmission,
      requestTimeoutMs: TRANSLATION_TIMEOUT_MS,
    }),
    instructions: params.instructions,
    prompt: params.userPrompt,
    temperature: 0.1,
    maxRetries: 0,
    streamRetries: 0,
    timeout: TRANSLATION_TIMEOUT_MS,
    providerOptions: TRANSLATION_PROVIDER_OPTIONS,
    abortSignal: params.abortSignal,
    output: translationArrayOutput(Math.max(1, params.blockCount)),
  });
}
