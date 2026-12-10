import { z } from "zod";

const FORBIDDEN_INLINE_MARKERS = /\[\[|<<<|>>>|\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/i;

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
    .map((text) =>
      normalizeBulletText(text)
        .replace(/\[\[[^\]]*\]?\]?/g, "")
        .replace(/<<<[^>]*>?/g, "")
        .trim()
    )
    .filter((text) => text.length >= 4)
    .map((text) => `- ${text}`)
    .join("\n")
    .trim();
}
