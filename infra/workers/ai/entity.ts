import { generateText, Output } from "ai";
import { z } from "zod";
import { createReaderPodLanguageModel, type ReaderPodAIEnv } from "./provider";

export const EntityResolutionSchema = z.object({
  display_name: z
    .string()
    .min(2)
    .max(80)
    .describe("Canonical human-readable author or publication display name. Never a raw domain."),
  is_personal_site: z
    .boolean()
    .describe("Whether the site is primarily one person's personal site or blog."),
  feed_url: z
    .string()
    .max(1000)
    .optional()
    .describe("Absolute RSS or Atom feed URL only when clearly indicated."),
  avatar_url: z
    .string()
    .max(1000)
    .optional()
    .describe("Absolute author or publication avatar image URL only when clearly indicated."),
});

export type EntityResolutionOutput = z.infer<typeof EntityResolutionSchema>;

export async function generateEntityResolution(params: {
  env: ReaderPodAIEnv;
  instructions: string;
  userPrompt: string;
}): Promise<EntityResolutionOutput> {
  const result = await generateText({
    model: createReaderPodLanguageModel(params.env, {
      action: "entity:resolve_structured",
      trigger: "user_request_entity_resolve",
    }),
    instructions: params.instructions,
    prompt: params.userPrompt,
    temperature: 0.1,
    maxRetries: 0,
    timeout: 20_000,
    providerOptions: {
      cloudflareAiGateway: {
        reasoningEffort: "low",
      },
    },
    output: Output.object({
      name: "entity_resolution",
      description: "Canonical display name and site metadata for a reading-app entity",
      schema: EntityResolutionSchema,
    }),
  });
  if (result.finishReason !== "stop") {
    throw new Error(`AI SDK structured entity resolution finished with provider reason ${result.finishReason || "unknown"}`);
  }
  return result.output;
}
