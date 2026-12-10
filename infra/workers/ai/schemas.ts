import { z } from "zod";

const FORBIDDEN_INLINE_MARKERS = /\[\[|<<<|>>>|\[(?:\d+\s*[,;、]?\s*)+\]|\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/i;

export const CleanSummaryBulletSchema = z
  .string()
  .min(8)
  .max(240)
  .describe("One crisp plain-prose takeaway sentence. Never include brackets, locator IDs, citation tags, or control markers.")
  .refine((value) => !FORBIDDEN_INLINE_MARKERS.test(value), {
    message: "summary bullets must not contain inline citation or control markers",
  });

export const ArticleSummarySchema = z.object({
  bullets: z.array(CleanSummaryBulletSchema).min(4).max(5),
});

export type ArticleSummaryOutput = z.infer<typeof ArticleSummarySchema>;

export const CleanFolioAnswerMarkdownSchema = z
  .string()
  .min(1)
  .max(4000)
  .describe("Clean Markdown answer prose. Never include locator IDs, bracketed citation tags, or control markers.")
  .refine((value) => !FORBIDDEN_INLINE_MARKERS.test(value), {
    message: "answer markdown must not contain inline citation or control markers",
  });

export const FolioChatResponseSchema = z.object({
  answerMarkdown: CleanFolioAnswerMarkdownSchema,
  citedBlockIds: z
    .array(z.string().min(1).max(120))
    .max(3)
    .describe("Exact locator_id values from <article_blocks> supporting the answer. Use [] when no article block directly supports it."),
  suggestedFollowUps: z
    .array(z.string().min(4).max(180))
    .min(2)
    .max(3)
    .describe("2-3 short, natural follow-up questions in the response language."),
});

export type FolioChatResponseOutput = z.infer<typeof FolioChatResponseSchema>;

function stripPartialControlMarkers(text: string): string {
  return text
    .replace(/\[\[[\s\S]*/g, "")
    .replace(/<<<[\s\S]*/g, "")
    .replace(/\[(?:\d+\s*[,;、]?\s*)+\]/g, "")
    .replace(/\[(?:\d*\s*[,;、]?\s*)*$/g, "");
}

export function visibleChatAnswerFromPartial(partial: unknown): string {
  if (!partial || typeof partial !== "object" || !("answerMarkdown" in partial)) return "";
  const answer = (partial as { answerMarkdown?: unknown }).answerMarkdown;
  if (typeof answer !== "string") return "";
  return stripPartialControlMarkers(answer);
}

function normalizeBulletText(text: string): string {
  return text
    .replace(/^\s*(?:[-*•]\s+|\d{1,3}[.)]\s+|\d{1,3}、\s*)/, "")
    .replace(/\s+/g, " ")
    .replace(/\s+([，。！？；：、.,!?;:])/g, "$1")
    .trim();
}

export function summaryBulletsToMarkdown(bullets: readonly string[]): string {
  return bullets
    .map(normalizeBulletText)
    .filter((text) => text.length > 0)
    .map((text) => `- ${text}`)
    .join("\n")
    .trim();
}

export function visibleSummaryMarkdownFromPartial(partial: unknown): string {
  if (!partial || typeof partial !== "object" || !("bullets" in partial)) return "";
  const bullets = (partial as { bullets?: unknown }).bullets;
  if (!Array.isArray(bullets)) return "";
  return bullets
    .filter((text): text is string => typeof text === "string")
    .map((text) => stripPartialControlMarkers(normalizeBulletText(text)).trim())
    .filter((text) => text.length >= 4)
    .map((text) => `- ${text}`)
    .join("\n")
    .trim();
}
