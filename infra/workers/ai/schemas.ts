import { z } from "zod";

function isDigitChar(char: string | undefined): boolean {
  return char !== undefined && char >= "0" && char <= "9";
}

function isWordChar(char: string | undefined): boolean {
  return char !== undefined && /[A-Za-z0-9_]/.test(char);
}

function fillMask(mask: boolean[], start: number, end: number): void {
  for (let index = start; index < end; index += 1) mask[index] = true;
}

function computeMarkdownCodeMask(text: string): boolean[] {
  const mask = new Array<boolean>(text.length).fill(false);

  let inFence = false;
  let fenceChar = "";
  let fenceLength = 0;
  let lineStart = 0;
  while (lineStart < text.length) {
    const newlineIndex = text.indexOf("\n", lineStart);
    const lineEnd = newlineIndex === -1 ? text.length : newlineIndex + 1;
    const line = text.slice(lineStart, lineEnd);
    const fenceMatch = /^ {0,3}(`{3,}|~{3,})/.exec(line);
    if (fenceMatch) {
      const marker = fenceMatch[1];
      if (!inFence) {
        inFence = true;
        fenceChar = marker[0];
        fenceLength = marker.length;
      } else if (marker[0] === fenceChar && marker.length >= fenceLength) {
        fillMask(mask, lineStart, lineEnd);
        inFence = false;
        lineStart = lineEnd;
        continue;
      }
    }
    if (inFence) fillMask(mask, lineStart, lineEnd);
    lineStart = lineEnd;
  }

  const remainingBacktickRuns = new Map<number, number>();
  for (let index = 0; index < text.length; index += 1) {
    if (mask[index] || text[index] !== "`") continue;
    let end = index + 1;
    while (end < text.length && text[end] === "`") end += 1;
    const length = end - index;
    remainingBacktickRuns.set(length, (remainingBacktickRuns.get(length) || 0) + 1);
    index = end - 1;
  }

  let activeInlineLength: number | null = null;
  for (let index = 0; index < text.length; index += 1) {
    if (mask[index]) continue;
    if (text[index] !== "`") {
      if (activeInlineLength !== null) mask[index] = true;
      continue;
    }

    let end = index + 1;
    while (end < text.length && text[end] === "`") end += 1;
    const length = end - index;
    const remaining = (remainingBacktickRuns.get(length) || 0) - 1;
    remainingBacktickRuns.set(length, remaining);

    if (activeInlineLength === null) {
      if (remaining > 0) {
        activeInlineLength = length;
        fillMask(mask, index, end);
      }
    } else {
      fillMask(mask, index, end);
      if (length === activeInlineLength) activeInlineLength = null;
    }
    index = end - 1;
  }

  return mask;
}

function numericBracketEnd(text: string, start: number): number {
  if (text[start] !== "[") return 0;
  let index = start + 1;
  let sawDigit = false;
  while (index < text.length) {
    const char = text[index];
    if (isDigitChar(char)) {
      sawDigit = true;
      index += 1;
      continue;
    }
    if (char === "," || char === ";" || char === "、" || /\s/.test(char)) {
      index += 1;
      continue;
    }
    if (char === "]") return sawDigit ? index + 1 : 0;
    return 0;
  }
  return 0;
}

function isNumericBracketPartialAtEnd(text: string, start: number): boolean {
  if (text[start] !== "[") return false;
  for (let index = start + 1; index < text.length; index += 1) {
    const char = text[index];
    if (!isDigitChar(char) && char !== "," && char !== ";" && char !== "、" && !/\s/.test(char)) {
      return false;
    }
  }
  return true;
}

function locatorTokenEnd(text: string, start: number): number {
  if (start > 0 && isWordChar(text[start - 1])) return 0;
  const stem = text.slice(start, start + 3).toLowerCase();
  if (stem !== "blk" && stem !== "seg") return 0;
  let index = start + 3;
  if (text[index] !== "_") return 0;
  index += 1;
  if ((text[index] || "").toLowerCase() !== "v") return 0;
  index += 1;
  const digitStart = index;
  while (isDigitChar(text[index])) index += 1;
  if (index === digitStart || text[index] !== "_") return 0;
  index += 1;
  const suffixStart = index;
  while (isWordChar(text[index])) index += 1;
  return index > suffixStart ? index : 0;
}

function isLocatorPrefixAtEnd(text: string, start: number): boolean {
  if (start > 0 && isWordChar(text[start - 1])) return false;
  const rest = text.slice(start);
  if (!rest) return false;
  const lower = rest.toLowerCase();
  if (lower.length <= 3) return "blk".startsWith(lower) || "seg".startsWith(lower);
  const stem = lower.startsWith("blk") ? "blk" : lower.startsWith("seg") ? "seg" : null;
  if (!stem || rest[3] !== "_") return false;
  if (rest.length === 4) return true;
  if ((rest[4] || "").toLowerCase() !== "v") return false;
  if (rest.length === 5) return true;
  let index = 5;
  while (index < rest.length && isDigitChar(rest[index])) index += 1;
  if (index === 5) return false;
  if (index === rest.length) return true;
  if (rest[index] !== "_") return false;
  if (index === rest.length - 1) return true;
  index += 1;
  while (index < rest.length && isWordChar(rest[index])) index += 1;
  return index === rest.length;
}

function firstUnclosedInlineCodeStart(text: string, codeMask: boolean[]): number {
  let activeLength: number | null = null;
  let activeStart = -1;
  for (let index = 0; index < text.length; index += 1) {
    if (codeMask[index] || text[index] !== "`") continue;
    let end = index + 1;
    while (end < text.length && text[end] === "`") end += 1;
    const length = end - index;
    if (activeLength === null) {
      activeLength = length;
      activeStart = index;
    } else if (length === activeLength) {
      activeLength = null;
      activeStart = -1;
    }
    index = end - 1;
  }
  return activeLength === null ? -1 : activeStart;
}

function hasControlMarkerAt(text: string, index: number): boolean {
  return text.startsWith("[[", index) || text.startsWith("<<<", index) || text.startsWith(">>>", index);
}

function containsForbiddenInlineMarkers(text: string): boolean {
  const codeMask = computeMarkdownCodeMask(text);
  for (let index = 0; index < text.length; index += 1) {
    if (hasControlMarkerAt(text, index) || locatorTokenEnd(text, index) > 0) return true;
    if (!codeMask[index] && numericBracketEnd(text, index) > 0) return true;
  }
  return false;
}

function stripPartialControlMarkers(text: string): string {
  const codeMask = computeMarkdownCodeMask(text);
  const unclosedInlineCodeStart = firstUnclosedInlineCodeStart(text, codeMask);
  const scanEnd = unclosedInlineCodeStart === -1 ? text.length : unclosedInlineCodeStart;
  const scannedText = text.slice(0, scanEnd);
  let visible = "";
  let index = 0;
  while (index < scanEnd) {
    if (hasControlMarkerAt(text, index)) break;

    const locatorEnd = locatorTokenEnd(text, index);
    if (locatorEnd > 0) {
      index = locatorEnd;
      continue;
    }

    if (!codeMask[index] && text[index] === "[") {
      const bracketEnd = numericBracketEnd(text, index);
      if (bracketEnd > 0) {
        index = bracketEnd;
        continue;
      }
      if (isNumericBracketPartialAtEnd(scannedText, index)) break;
    }

    if (isLocatorPrefixAtEnd(scannedText, index)) break;
    const rest = text.slice(index, scanEnd);
    if (rest === "<" || rest === "<<" || rest === ">" || rest === ">>") break;

    visible += text[index];
    index += 1;
  }
  return visible;
}

export const CleanSummaryBulletSchema = z
  .string()
  .min(8)
  .max(240)
  .describe("One crisp plain-prose takeaway sentence. Never include brackets, locator IDs, citation tags, or control markers.")
  .refine((value) => !containsForbiddenInlineMarkers(value), {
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
  .refine((value) => !containsForbiddenInlineMarkers(value), {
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
