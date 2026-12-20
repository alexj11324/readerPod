/**
 * ReaderPod Canonical Feed Parser (Content G — Issue #38)
 *
 * Single Source of Truth (SSOT) for RSS 2.0, RDF (RSS 1.0), Atom 1.0, and JSON Feed 1.0/1.1
 * parsing inside Cloudflare Workers, backed by `feedsmith` (MIT, zero Node built-ins).
 *
 * Replaces duplicate hand-rolled regex XML parsers across `discover.ts`, `author-rsshub.ts`,
 * `authors.ts`, and `extract.ts`.
 *
 * Security & Cost Contract:
 * - Zero outbound network calls, zero Firecrawl calls, zero LLM calls.
 * - Rejects XXE / DTD / ENTITY declarations before XML parsing.
 * - Rejects private/loopback/link-local SSRF URLs and non-HTTP(S) schemes.
 * - Enforces hard payload size caps to prevent CPU/memory exhaustion in V8 isolates.
 */

import { parseFeed } from "feedsmith";
import { feedEntryIdentity } from "./article-identity";
import { XMLValidator } from "fast-xml-parser";
import { parseHTML } from "linkedom/worker";
import { readBoundedBytes } from "./bounded-body";

export const FEED_PARSER_VERSION = "feedsmith_v1" as const;
export const MAX_FEED_INPUT_CHARS = 4 * 1024 * 1024;
const MAX_FEED_INPUT_BYTES = 4 * 1024 * 1024;
const DEFAULT_MAX_ENTRIES = 100;

export type CanonicalFeedFormat = "rss" | "atom" | "rdf" | "json";
export type FeedBodyCompleteness = "full" | "summary_only" | "partial" | "empty";

export interface FeedSummaryLinkSpan {
  kind: "link";
  start: number;
  end: number;
  href: string;
}

export interface CanonicalFeedEnclosure {
  url: string;
  type: string | null;
  length: number | null;
}

export interface CanonicalPodcastMeta {
  audio_url: string | null;
  duration: string | null;
  transcript_url: string | null;
  transcript_type: string | null;
  season: number | null;
  episode: number | null;
}

export interface CanonicalFeedEntry {
  guid: string | null;
  url: string;
  title: string;
  published_at: string | null;
  updated_at: string | null;
  authors: string[];
  primary_author: string | null;
  /** True when the item declares authorship even if the declaration has no displayable name. */
  has_explicit_authorship?: boolean;
  summary_html: string | null;
  summary_text: string | null;
  summary_rich_spans?: FeedSummaryLinkSpan[];
  content_html: string | null;
  content_text: string | null;
  has_full_content: boolean;
  body_completeness: FeedBodyCompleteness;
  source_name: string | null;
  /** Publisher root URL carried by RSS 2.0 `<source url="...">` when present. */
  source_url?: string | null;
  cover_image_url: string | null;
  enclosures: CanonicalFeedEnclosure[];
  podcast: CanonicalPodcastMeta | null;
  categories: string[];
}

export interface CanonicalFeedDocument {
  parser_version: typeof FEED_PARSER_VERSION;
  format: CanonicalFeedFormat;
  generator?: string | null;
  feed_url: string;
  base_url: string;
  title: string | null;
  description: string | null;
  site_url: string | null;
  avatar_url: string | null;
  author_name: string | null;
  /** Feed-channel identity metadata (copyright/owner/feed author) used only for source ownership verification, never as per-item byline truth. */
  channel_identity_names?: string[];
  next_page_url: string | null;
  distinct_authors: string[];
  entries: CanonicalFeedEntry[];
}

export interface ParseCanonicalFeedOptions {
  contentType?: string;
  maxEntries?: number;
  /** Internal observer: number of entries before URL/shape filtering. */
  onRawEntryCount?: (count: number) => void;
  allowRelativeToBase?: boolean;
  /** Opt-in channel identity for source discovery, never an article-level assertion. */
  includeGenerator?: boolean;
}

const TRACKING_IMG_RE =
  /(?:pixel|beacon|spacer|1x1|feedburner\.com\/~|doubleclick\.net|gravatar\.com|facebook\.com\/tr|\/open(?:\?|$)|\/track\/|eotrx\.substackcdn\.com\/open|substack\.com\/api\/v1\/email\/open)/i;

const PRIVATE_OR_LOCAL_HOST_RE =
  /^(?:localhost|127(?:\.\d{1,3}){3}|10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2}|169\.254(?:\.\d{1,3}){2}|0\.0\.0\.0|\[?::1\]?|\[?fe80:.*|\[?fc[0-9a-f]{2}:.*|\[?fd[0-9a-f]{2}:.*|.*\.local|.*\.internal)$/i;

/**
 * Strip DOCTYPE / ENTITY declarations to prevent XXE or billion-laughs entity expansion.
 */
export function stripUnsafeXmlDeclarations(raw: string): string {
  return raw
    .replace(/<!DOCTYPE\b[\s\S]*?(?:\]\s*>|>)/gi, "")
    .replace(/<!ENTITY\b[^>]*>/gi, "");
}

export function isSafePublicHttpUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
    const host = parsed.hostname.toLowerCase();
    if (!host || PRIVATE_OR_LOCAL_HOST_RE.test(host)) return false;
    return true;
  } catch {
    return false;
  }
}

export function resolveFeedUrl(raw: unknown, baseUrl: string): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (/^(?:javascript|vbscript|data|file):/i.test(trimmed)) return null;
  try {
    const normalized = trimmed.startsWith("//") ? `https:${trimmed}` : trimmed;
    const resolved = new URL(normalized, baseUrl).toString();
    return isSafePublicHttpUrl(resolved) ? resolved : null;
  } catch {
    return null;
  }
}

const NAMED_HTML_ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
};

function decodeHtmlEntitiesBasic(raw: string): string {
  return raw.replace(/&(?:#x([0-9a-f]+)|#(\d+)|([a-z]+));/gi, (match, hex?: string, dec?: string, named?: string) => {
    if (hex) {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : "";
    }
    if (dec) {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : "";
    }
    if (named) {
      const mapped = NAMED_HTML_ENTITIES[named.toLowerCase()];
      if (mapped !== undefined) return mapped;
    }
    return match;
  });
}

export function stripHtmlToPlainText(raw: string | null | undefined): string {
  if (!raw) return "";
  if (!raw.includes("<")) {
    return decodeHtmlEntitiesBasic(raw).replace(/\u00a0/g, " ").replace(/\s+/g, " ").trim();
  }
  const { document } = parseHTML(`<!DOCTYPE html><html><body>${raw}</body></html>`);
  for (const el of Array.from(document.querySelectorAll("script, style, noscript"))) {
    el.remove();
  }
  return (document.body?.textContent || "")
    .replace(/\u00a0/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

/** Extract normalized plain text and UTF-16 safe HTTP(S) link spans from an HTML summary in a single DOM pass. */
function extractHtmlSummaryTextAndSpans(
  html: string,
  baseUrl?: string
): { text: string; spans: FeedSummaryLinkSpan[] } {
  if (!html.includes("<") || html.length > 65_536) {
    return { text: stripHtmlToPlainText(html), spans: [] };
  }
  try {
    const { document } = parseHTML(`<!DOCTYPE html><html><body>${html}</body></html>`);
    for (const el of Array.from(document.querySelectorAll("script, style, noscript"))) el.remove();
    const body = document.body;
    if (!body) return { text: "", spans: [] };

    let out = "";
    let pendingSpace = false;
    const anchorRanges = new Map<Element, { start: number; end: number }>();
    const walker = document.createTreeWalker(body, 4); // NodeFilter.SHOW_TEXT

    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const value = (node.textContent || "").replace(/\u00a0/g, " ");
      if (!value) continue;
      const anchor = node.parentElement?.closest("a[href]") ?? null;
      for (let i = 0; i < value.length; i += 1) {
        const ch = value[i];
        if (/\s/.test(ch)) {
          if (out.length > 0) pendingSpace = true;
          continue;
        }
        if (pendingSpace) {
          out += " ";
          pendingSpace = false;
        }
        const pos = out.length;
        out += ch;
        if (anchor) {
          const prior = anchorRanges.get(anchor);
          if (prior) prior.end = out.length;
          else anchorRanges.set(anchor, { start: pos, end: out.length });
        }
      }
    }

    const spans: FeedSummaryLinkSpan[] = [];
    for (const [anchor, range] of anchorRanges) {
      const rawHref = anchor.getAttribute("href")?.trim();
      if (!rawHref || rawHref.startsWith("#")) continue;
      const resolved = baseUrl
        ? resolveFeedUrl(rawHref, baseUrl)
        : /^https?:\/\//i.test(rawHref) && isSafePublicHttpUrl(rawHref)
          ? rawHref
          : null;
      if (!resolved || resolved.length > 2_048) continue;
      try {
        const target = new URL(resolved);
        if (target.username || target.password) continue;
        const href = target.toString();
        if (range.end <= range.start || range.end > out.length) continue;
        if (range.start < (spans.at(-1)?.end ?? 0)) continue;
        spans.push({ kind: "link", start: range.start, end: range.end, href });
      } catch {
        continue;
      }
    }
    return { text: out, spans };
  } catch {
    return { text: stripHtmlToPlainText(html), spans: [] };
  }
}

function normalizeIsoDate(raw: unknown): string | null {
  if (!raw) return null;
  if (raw instanceof Date) {
    return Number.isFinite(raw.getTime()) ? raw.toISOString() : null;
  }
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const ms = Date.parse(trimmed);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

function normalizeAuthorLabel(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  let cleaned = stripHtmlToPlainText(raw);
  // Handle "email@domain.com (Display Name)" RSS 2.0 <author> format
  const parenMatch = /^[^\s@]+@[^\s@]+\s*\(([^)]+)\)$/.exec(cleaned);
  if (parenMatch?.[1]) {
    cleaned = parenMatch[1].trim();
  }
  cleaned = cleaned.replace(/^by\s+/i, "").trim();
  if (!cleaned || cleaned.length > 140) return null;
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(cleaned)) return null;
  return cleaned;
}

function dedupeStrings(values: Array<string | null | undefined>): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const val of values) {
    const trimmed = (val || "").trim();
    if (!trimmed) continue;
    const key = trimmed.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(trimmed);
  }
  return out;
}

function extractTextValue(node: unknown): string | null {
  if (typeof node === "string") {
    const t = node.trim();
    return t || null;
  }
  if (node && typeof node === "object" && "value" in node) {
    const v = (node as { value?: unknown }).value;
    if (typeof v === "string") {
      const t = v.trim();
      return t || null;
    }
  }
  return null;
}

function extractFirstEditorialImageFromHtml(html: string | null, baseUrl: string): string | null {
  if (!html) return null;
  const imgRegex = /<img\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = imgRegex.exec(html)) !== null) {
    const tag = match[0];
    const widthMatch = /\bwidth\s*=\s*["']?(\d+)/i.exec(tag);
    const heightMatch = /\bheight\s*=\s*["']?(\d+)/i.exec(tag);
    const w = widthMatch ? Number.parseInt(widthMatch[1], 10) : null;
    const h = heightMatch ? Number.parseInt(heightMatch[1], 10) : null;
    if ((w !== null && w <= 2) || (h !== null && h <= 2)) continue;
    if (w !== null && h !== null && w <= 32 && h <= 32) continue;

    const attrPriority = ["data-original", "data-src", "data-lazy-src", "src"];
    let rawSrc = "";
    for (const attrName of attrPriority) {
      const attrRe = new RegExp(
        `\\b${attrName}\\s*=\\s*(?:"([^"]+)"|'([^']+)'|([^\\s>]+))`,
        "i"
      );
      const attrMatch = attrRe.exec(tag);
      const val = (attrMatch?.[1] || attrMatch?.[2] || attrMatch?.[3] || "").trim();
      if (val && !val.startsWith("data:")) {
        rawSrc = val;
        break;
      }
    }
    if (!rawSrc) continue;
    const decoded = decodeHtmlEntitiesBasic(rawSrc);
    if (!decoded || TRACKING_IMG_RE.test(decoded)) continue;
    const resolved = resolveFeedUrl(decoded, baseUrl);
    if (resolved && !TRACKING_IMG_RE.test(resolved)) {
      return resolved;
    }
  }
  return null;
}

function isImageUrlOrMime(url: string, mime?: string | null): boolean {
  if (mime && mime.toLowerCase().startsWith("image/")) return true;
  return /\.(?:jpe?g|png|webp|gif|avif)(?:[?#]|$)/i.test(url);
}

function isAudioUrlOrMime(url: string, mime?: string | null): boolean {
  if (mime && mime.toLowerCase().startsWith("audio/")) return true;
  return /\.(?:mp3|m4a|aac|ogg|opus|wav)(?:[?#]|$)/i.test(url);
}

const PODCAST_TRANSCRIPT_MIME_RANK: Record<string, number> = {
  "application/json": 0,
  "application/podcast+json": 0,
  "text/vtt": 1,
  "application/srt": 2,
  "application/x-subrip": 2,
  "text/srt": 2,
  "text/plain": 3,
  "text/html": 4,
};

function selectBestPodcastTranscript(
  transcripts: Array<{ url?: string; type?: string }> | undefined,
  baseUrl: string
): { url: string; type: string | null } | null {
  if (!Array.isArray(transcripts) || transcripts.length === 0) return null;
  let best: { url: string; type: string | null; rank: number } | null = null;
  for (const item of transcripts) {
    const resolved = resolveFeedUrl(item?.url, baseUrl);
    if (!resolved) continue;
    const rawType = typeof item?.type === "string" && item.type.trim() ? item.type.trim() : null;
    const mime = (rawType || "").split(";")[0].trim().toLowerCase();
    let rank = mime ? (PODCAST_TRANSCRIPT_MIME_RANK[mime] ?? 5) : 5;
    if (!mime) {
      if (/\.json(?:[?#]|$)/i.test(resolved)) rank = 0;
      else if (/\.vtt(?:[?#]|$)/i.test(resolved)) rank = 1;
      else if (/\.srt(?:[?#]|$)/i.test(resolved)) rank = 2;
      else if (/\.txt(?:[?#]|$)/i.test(resolved)) rank = 3;
      else if (/\.html?(?:[?#]|$)/i.test(resolved)) rank = 4;
    }
    if (!best || rank < best.rank) {
      best = { url: resolved, type: rawType, rank };
    }
  }
  return best ? { url: best.url, type: best.type } : null;
}

function appendMediaNamespacePlaybackEnclosures(
  media: Record<string, unknown> | undefined,
  baseUrl: string,
  enclosures: CanonicalFeedEnclosure[]
): void {
  if (!media) return;
  const addItems = (items: unknown): void => {
    if (!Array.isArray(items)) return;
    for (const item of items) {
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const rawUrl = typeof rec.url === "string" ? rec.url : null;
      if (!rawUrl) continue;
      const medium = typeof rec.medium === "string" ? rec.medium.toLowerCase() : "";
      const type = typeof rec.type === "string" ? rec.type.toLowerCase() : "";
      const isPlayback =
        medium === "audio" ||
        medium === "video" ||
        type.startsWith("audio/") ||
        type.startsWith("video/") ||
        /\.(?:mp3|m4a|ogg|wav|aac|mp4|m4v|mov|webm)(?:[?#]|$)/i.test(rawUrl);
      if (!isPlayback) continue;
      const resolved = resolveFeedUrl(rawUrl, baseUrl);
      if (!resolved) continue;
      if (enclosures.some((existing) => existing.url === resolved)) continue;
      const normalizedType =
        typeof rec.type === "string" && rec.type.trim()
          ? rec.type
          : medium === "audio" || medium === "video"
            ? `${medium}/*`
            : medium || null;
      enclosures.push({
        url: resolved,
        type: normalizedType,
        length: typeof rec.fileSize === "number" ? rec.fileSize : null,
      });
    }
  };

  addItems(media.contents);
  if (Array.isArray(media.groups)) {
    for (const group of media.groups) {
      if (!group || typeof group !== "object") continue;
      addItems((group as Record<string, unknown>).contents);
    }
  }
}

function resolveMediaNamespaceCover(media: Record<string, unknown> | undefined, baseUrl: string): string | null {
  if (!media) return null;

  const pickBest = (items: unknown): string | null => {
    if (!Array.isArray(items)) return null;
    let bestUrl: string | null = null;
    let bestWidth = -1;
    for (const item of items) {
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const rawUrl = typeof rec.url === "string" ? rec.url : null;
      if (!rawUrl || TRACKING_IMG_RE.test(rawUrl)) continue;
      const medium = typeof rec.medium === "string" ? rec.medium.toLowerCase() : "";
      const type = typeof rec.type === "string" ? rec.type.toLowerCase() : "";
      if (medium && medium !== "image" && !type.startsWith("image/")) continue;
      if (!medium && type && !type.startsWith("image/")) continue;
      const resolved = resolveFeedUrl(rawUrl, baseUrl);
      if (!resolved) continue;
      const w = typeof rec.width === "number" ? rec.width : 0;
      const h = typeof rec.height === "number" ? rec.height : 0;
      if ((w > 0 && w <= 32) || (h > 0 && h <= 32)) continue;
      if (w > bestWidth) {
        bestWidth = w;
        bestUrl = resolved;
      } else if (!bestUrl) {
        bestUrl = resolved;
      }
    }
    return bestUrl;
  };

  const direct = pickBest(media.contents) || pickBest(media.thumbnails);
  if (direct) return direct;

  if (Array.isArray(media.groups)) {
    for (const group of media.groups) {
      if (!group || typeof group !== "object") continue;
      const g = group as Record<string, unknown>;
      const fromGroup = pickBest(g.contents) || pickBest(g.thumbnails);
      if (fromGroup) return fromGroup;
    }
  }
  return null;
}

const TRUNCATION_TEXT_SUFFIX_RE =
  /(?:\.\.\.|…|\[\.\.\.\]|\[…\]|\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*)\s*$/i;

const TRUNCATION_LINK_HTML_RE =
  /<a\b[^>]*>\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*\s*<\/a>\s*(?:<\/(?:p|div|span)>\s*)*$/i;

export function hasTruncationSignal(rawHtml: string | null, plainText: string): boolean {
  const trimmedText = plainText.trim();
  if (!trimmedText) return false;
  if (TRUNCATION_TEXT_SUFFIX_RE.test(trimmedText)) return true;
  if (rawHtml && TRUNCATION_LINK_HTML_RE.test(rawHtml.trim())) return true;
  return false;
}

const RICH_DESCRIPTION_BLOCK_TAG_RE = /<(?:p|img|h[1-6]|figure|blockquote|ul|ol|pre)\b/gi;

/**
 * Determines whether an RSS 2.0 `<description>` carries a full, non-truncated HTML body
 * (as emitted by RSSHub routes like `rsshub://sspai/index` when `<content:encoded>` is absent).
 * Never promotes truncated summaries (e.g. `...查看全文`, `Read more`, ellipsis) or short teasers.
 */
export function shouldPromoteRssDescriptionToContent(
  summaryHtml: string | null,
  summaryText: string | null
): boolean {
  if (!summaryHtml) return false;
  const trimmedText = (summaryText || "").trim();
  if (!trimmedText) return false;
  if (hasTruncationSignal(summaryHtml, trimmedText)) return false;
  if (trimmedText.length >= 240) {
    return true;
  }
  if (trimmedText.length >= 120) {
    const blockMatches = summaryHtml.match(RICH_DESCRIPTION_BLOCK_TAG_RE);
    if (blockMatches && blockMatches.length >= 2) return true;
  }
  return false;
}

export function classifyBodyCompleteness(
  contentHtml: string | null,
  contentText: string | null,
  summaryText: string | null
): { hasFullContent: boolean; completeness: FeedBodyCompleteness } {
  const cText = (contentText || stripHtmlToPlainText(contentHtml)).trim();
  const sText = (summaryText || "").trim();
  if (cText.length > 0 && hasTruncationSignal(contentHtml, cText)) {
    return {
      hasFullContent: false,
      completeness: cText.length >= 240 ? "partial" : "summary_only",
    };
  }
  if (cText.length >= 120 && cText.length >= sText.length) {
    return { hasFullContent: true, completeness: "full" };
  }
  if (cText.length > 0 && sText.length === 0) {
    return {
      hasFullContent: false,
      completeness: cText.length >= 60 ? "partial" : "summary_only",
    };
  }
  if (sText.length > 0) {
    return { hasFullContent: false, completeness: "summary_only" };
  }
  return { hasFullContent: false, completeness: "empty" };
}


// Check and parse the same document. A leading newline before an XML
// declaration must not make publisher validation disagree with Feedsmith.
function normalizeFeedInput(raw: string): string {
  const trimmed = raw.trimStart();
  if (!trimmed || /^<!doctype\s+html\b|^<html\b/i.test(trimmed)) return "";
  return trimmed.startsWith("{") ? trimmed : stripUnsafeXmlDeclarations(trimmed).trimStart();
}

// One lookahead byte distinguishes known transport truncation from malformed
// XML or a complete feed exactly at its limit. No second request or pagination.
export async function readFeedText(response: Response, options: { maxBytes?: number; timeoutMs?: number } = {}) {
  return (await readFeedEnvelope(response, options)).text;
}

// A complete prefix is not permission to seal validators for the omitted suffix.
export async function readFeedEnvelope(
  response: Response,
  { maxBytes = MAX_FEED_INPUT_BYTES, timeoutMs = 8_000 } = {},
): Promise<{ text: string; clipped: boolean }> {
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 1 || maxBytes > MAX_FEED_INPUT_BYTES) {
    throw new RangeError("invalid_feed_budget");
  }
  const bytes = await readBoundedBytes(response, maxBytes + 1, timeoutMs);
  const clipped = bytes.length > maxBytes;
  const text = new TextDecoder().decode(bytes.subarray(0, maxBytes), { stream: clipped });
  const bounded = clipped ? completeXmlPrefix(text) : text;
  const input = normalizeFeedInput(bounded ?? "");
  // Feedsmith tolerates some unterminated XML. Validate the document with
  // its underlying XML library before allowing a conditional feed checkpoint.
  return { text: input.startsWith("<") && XMLValidator.validate(input) !== true ? "" : input, clipped };
}

/**
 * Returns a well-formed XML prefix ending at the latest complete RSS/Atom entry before
 * `maxChars`. Feeds are reverse-chronological recall inputs: a bounded complete prefix is
 * useful evidence, whereas slicing bytes mid-tag produces a malformed document and falsely
 * looks like an empty/unparseable source.
 */
export function truncateXmlFeedAtCompleteEntry(rawText: string, maxChars: number): string | null {
  if (!rawText || rawText.length <= maxChars) return rawText;
  return completeXmlPrefix(rawText.slice(0, Math.max(0, maxChars)));
}

function completeXmlPrefix(rawText: string): string | null {
  let endIndex = -1;
  for (const closeTag of ["</item>", "</entry>"]) {
    const closeIndex = rawText.lastIndexOf(closeTag);
    if (closeIndex >= 0) endIndex = Math.max(endIndex, closeIndex + closeTag.length);
  }
  if (endIndex <= 0) return null;
  const rootMatch = rawText.match(/^\s*(?:<\?[\s\S]*?\?>\s*|<!--[\s\S]*?-->\s*)*<([A-Za-z_][\w:.-]*)(?:\s|>)/);
  if (!rootMatch) return null;
  const rootName = rootMatch[1];
  let prefix = rawText.slice(0, endIndex);
  const channelOpenMatches = Array.from(prefix.matchAll(/<channel(?:\s|>)/gi));
  const channelCloseMatches = Array.from(prefix.matchAll(/<\/channel\s*>/gi));
  const lastChannelOpen = channelOpenMatches.length ? channelOpenMatches[channelOpenMatches.length - 1].index ?? -1 : -1;
  const lastChannelClose = channelCloseMatches.length ? channelCloseMatches[channelCloseMatches.length - 1].index ?? -1 : -1;
  if (lastChannelOpen > lastChannelClose) {
    prefix += "\n</channel>";
  }
  return `${prefix}\n</${rootName}>`;
}

/**
 * Parse any RSS 2.0, RDF (RSS 1.0), Atom 1.0, or JSON Feed 1.0/1.1 document into
 * ReaderPod's canonical feed contract using `feedsmith`.
 */
export function parseCanonicalFeed(
  rawText: string,
  feedUrl: string,
  options: ParseCanonicalFeedOptions = {}
): CanonicalFeedDocument | null {
  return parseFeedDocument(rawText, feedUrl, options);
}

export function parseCompleteCanonicalFeed(
  text: string, feedUrl: string, onRawEntryCount?: (count: number) => void, contentType?: string,
  options?: { preserveDuplicateUrls?: boolean }
) {
  const entries: CanonicalFeedEntry[] = [];
  const document = parseFeedDocument(text, feedUrl, {
    includeGenerator: true, onRawEntryCount, contentType, preserveDuplicateUrls: options?.preserveDuplicateUrls,
  }, entry => entries.push(entry));
  return document ? { ...document, entries } : null;
}

type AuthorFeedEntry = Pick<CanonicalFeedEntry,
  "url" | "title" | "published_at" | "primary_author" | "has_explicit_authorship" | "summary_text"
> & { podcast: boolean };

export interface AuthorFeedDocument {
  generator?: string | null;
  entries: AuthorFeedEntry[];
}

// Walk the byte-bounded representation once. Keep ordinary preview bodies
// only up to the caller's existing budget; observe public metadata separately.
export function observeFeed(text: string, feedUrl: string, previewEntries: number, onRawEntryCount?: (count: number) => void) {
  if (text.length > MAX_FEED_INPUT_CHARS || !Number.isSafeInteger(previewEntries) ||
      previewEntries < 0 || previewEntries > 1000) return null;
  const entries: AuthorFeedEntry[] = [];
  const preview: CanonicalFeedEntry[] = [];
  const doc = parseFeedDocument(text, feedUrl, { includeGenerator: true, onRawEntryCount }, entry => {
    if (preview.length < previewEntries) preview.push(entry);
    entries.push({ url: entry.url, title: entry.title, published_at: entry.published_at,
      primary_author: entry.primary_author, has_explicit_authorship: entry.has_explicit_authorship,
      summary_text: entry.summary_text?.slice(0, 420) ?? null, podcast: !!entry.podcast });
  });
  return doc ? { preview: { ...doc, entries: preview }, metadata: { generator: doc.generator, entries } } : null;
}

export function parseAuthorFeed(text: string, feedUrl: string): AuthorFeedDocument | null {
  return observeFeed(text, feedUrl, 0)?.metadata ?? null;
}

function parseFeedDocument(
  rawText: string,
  feedUrl: string,
  options: ParseCanonicalFeedOptions & { preserveDuplicateUrls?: boolean },
  project?: (entry: CanonicalFeedEntry) => void,
): CanonicalFeedDocument | null {
  if (!rawText || typeof rawText !== "string") return null;
  if (rawText.length > MAX_FEED_INPUT_CHARS) {
    const bounded = truncateXmlFeedAtCompleteEntry(rawText, MAX_FEED_INPUT_CHARS);
    if (!bounded) return null;
    rawText = bounded;
  }

  const sanitizedInput = normalizeFeedInput(rawText);
  if (!sanitizedInput) return null;
  const maxEntries = Math.max(1, Math.min(1000, options.maxEntries ?? DEFAULT_MAX_ENTRIES));

  // If JSON input, ensure it's actually a JSON Feed (not an arbitrary API JSON response)
  if (sanitizedInput.startsWith("{")) {
    try {
      const probe = JSON.parse(sanitizedInput) as { version?: unknown; items?: unknown };
      const isJsonFeedVersion =
        typeof probe.version === "string" &&
        (() => {
          try {
            return new URL(probe.version).hostname.toLowerCase() === "jsonfeed.org";
          } catch {
            return false;
          }
        })();
      const hasJsonContentType = (options.contentType || "").toLowerCase().includes("json");
      if (!isJsonFeedVersion && !(hasJsonContentType && Array.isArray(probe.items))) {
        return null;
      }
    } catch {
      return null;
    }
  }

  let parsed: ReturnType<typeof parseFeed>;
  try {
    parsed = parseFeed(sanitizedInput);
  } catch {
    return null;
  }

  const format = parsed.format as CanonicalFeedFormat;
  const feed = parsed.feed as Record<string, unknown>;
  const distinctAuthorSet = new Set<string>();
  const entries: CanonicalFeedEntry[] = [];
  const emit = project ?? ((entry: CanonicalFeedEntry) => { entries.push(entry); });
  // Author columns must first check each byline. Other consumers still receive
  // one entry per URL, even during a complete feed capture.
  const seenUrlKeys = options.preserveDuplicateUrls ? null : new Set<string>();

  if (format === "json") {
    const title = stripHtmlToPlainText(extractTextValue(feed.title)) || null;
    const description = stripHtmlToPlainText(extractTextValue(feed.description)) || null;
    const siteUrl = resolveFeedUrl(feed.home_page_url, feedUrl);
    const nextPageUrl = resolveFeedUrl(feed.next_url, feedUrl);
    const feedAuthorsRaw = Array.isArray(feed.authors)
      ? feed.authors
      : feed.author
        ? [feed.author]
        : [];
    const firstFeedAuthor = feedAuthorsRaw[0] as { name?: string; avatar?: string } | undefined;
    const feedAuthorNames = dedupeStrings(
      feedAuthorsRaw.map((a) => normalizeAuthorLabel((a as { name?: string } | undefined)?.name))
    );
    const authorName = feedAuthorNames[0] || null;
    const avatarUrl =
      resolveFeedUrl(firstFeedAuthor?.avatar, feedUrl) ||
      resolveFeedUrl(feed.icon, feedUrl) ||
      null;

    const rawItems = Array.isArray(feed.items) ? feed.items : [];
    options.onRawEntryCount?.(rawItems.length);
    for (const rawItem of rawItems) {
      if (!rawItem || typeof rawItem !== "object") continue;
      const item = rawItem as Record<string, unknown>;
      const itemAuthorsRaw = Array.isArray(item.authors)
        ? item.authors
        : item.author
          ? [item.author]
          : [];
      const explicitAuthors = dedupeStrings(
        itemAuthorsRaw.map((a) =>
          a && typeof a === "object" ? normalizeAuthorLabel((a as { name?: string }).name) : null
        )
      );
      // JSON Feed top-level authors are defaults only when the item omits authorship entirely.
      // A URL-only item author is still explicit authorship and must not be replaced by feed authors.
      const hasExplicitAuthorship = itemAuthorsRaw.length > 0;
      const authors = explicitAuthors.length > 0 ? explicitAuthors : hasExplicitAuthorship ? [] : [...feedAuthorNames];
      for (const a of authors) distinctAuthorSet.add(a.toLowerCase());
      if (!project && entries.length >= maxEntries) continue;

      const url = resolveFeedUrl(item.url || item.external_url, feedUrl);
      const itemTitle = stripHtmlToPlainText(extractTextValue(item.title));
      if (!url || !itemTitle) continue;

      const urlKey = feedEntryIdentity(url);
      if (seenUrlKeys?.has(urlKey)) continue;
      seenUrlKeys?.add(urlKey);

      const contentHtml = typeof item.content_html === "string" && item.content_html.trim() ? item.content_html.trim() : null;
      const contentText =
        typeof item.content_text === "string" && item.content_text.trim()
          ? item.content_text.trim()
          : contentHtml
            ? stripHtmlToPlainText(contentHtml)
            : null;
      const summaryText = stripHtmlToPlainText(extractTextValue(item.summary)) || null;
      const { hasFullContent, completeness } = classifyBodyCompleteness(contentHtml, contentText, summaryText);

      const enclosures: CanonicalFeedEnclosure[] = [];
      if (Array.isArray(item.attachments)) {
        for (const att of item.attachments) {
          if (!att || typeof att !== "object") continue;
          const a = att as Record<string, unknown>;
          const aUrl = resolveFeedUrl(a.url, feedUrl);
          if (!aUrl) continue;
          enclosures.push({
            url: aUrl,
            type: typeof a.mime_type === "string" ? a.mime_type : null,
            length: typeof a.size_in_bytes === "number" ? a.size_in_bytes : null,
          });
        }
      }

      const coverImageUrl =
        resolveFeedUrl(item.image || item.banner_image, feedUrl) ||
        enclosures.find((e) => isImageUrlOrMime(e.url, e.type))?.url ||
        extractFirstEditorialImageFromHtml(contentHtml, url);

      emit({
        guid: typeof item.id === "string" && item.id.trim() ? item.id.trim() : null,
        url,
        title: itemTitle,
        published_at: normalizeIsoDate(item.date_published || item.date_modified),
        updated_at: normalizeIsoDate(item.date_modified),
        authors,
        primary_author: authors[0] || null,
        has_explicit_authorship: hasExplicitAuthorship,
        summary_html: null,
        summary_text: summaryText,
        content_html: contentHtml,
        content_text: contentText,
        has_full_content: hasFullContent,
        body_completeness: completeness,
        source_name: title,
        cover_image_url: coverImageUrl,
        enclosures,
        podcast: null,
        categories: Array.isArray(item.tags) ? dedupeStrings(item.tags.map((t) => (typeof t === "string" ? t : null))) : [],
      });
    }

    return {
      parser_version: FEED_PARSER_VERSION,
      format: "json",
      feed_url: feedUrl,
      base_url: feedUrl,
      title,
      description,
      site_url: siteUrl,
      avatar_url: avatarUrl,
      author_name: authorName,
      next_page_url: nextPageUrl,
      distinct_authors: Array.from(distinctAuthorSet),
      entries,
    };
  }

  if (format === "atom") {
    const xmlMeta = feed.xml as { base?: string } | undefined;
    const baseUrl = resolveFeedUrl(xmlMeta?.base, feedUrl) || feedUrl;
    const title = stripHtmlToPlainText(extractTextValue(feed.title)) || null;
    const description = stripHtmlToPlainText(extractTextValue(feed.subtitle)) || null;
    const feedLinks = Array.isArray(feed.links) ? (feed.links as Array<Record<string, unknown>>) : [];
    const siteLink = feedLinks.find((l) => (String(l.rel || "alternate").toLowerCase()) === "alternate");
    const nextLink = feedLinks.find((l) => String(l.rel || "").toLowerCase() === "next");
    const siteUrl = resolveFeedUrl(siteLink?.href, baseUrl);
    const nextPageUrl = resolveFeedUrl(nextLink?.href, baseUrl);
    const feedAuthorsRaw = Array.isArray(feed.authors) ? (feed.authors as Array<Record<string, unknown>>) : [];
    const feedAuthorNames = dedupeStrings(feedAuthorsRaw.map((a) => normalizeAuthorLabel(a?.name)));
    const authorName = feedAuthorNames[0] || null;
    const avatarUrl = resolveFeedUrl(feed.icon, baseUrl) || resolveFeedUrl(feed.logo, baseUrl);

    const rawEntries = Array.isArray(feed.entries) ? feed.entries : [];
    options.onRawEntryCount?.(rawEntries.length);
    for (const rawEntry of rawEntries) {
      if (!rawEntry || typeof rawEntry !== "object") continue;
      const entry = rawEntry as Record<string, unknown>;
      const entryXmlMeta = entry.xml as { base?: string } | undefined;
      const entryBase = resolveFeedUrl(entryXmlMeta?.base, baseUrl) || baseUrl;

      const entryAuthorsRaw = Array.isArray(entry.authors) ? (entry.authors as Array<Record<string, unknown>>) : [];
      const dc = entry.dc as { creators?: string[]; dates?: string[] } | undefined;
      const source = entry.source as { authors?: Array<Record<string, unknown>> } | undefined;
      const sourceAuthors = dedupeStrings(
        (Array.isArray(source?.authors) ? source.authors : []).map((a) => normalizeAuthorLabel(a?.name))
      );
      const explicitAuthors = dedupeStrings([
        ...entryAuthorsRaw.map((a) => normalizeAuthorLabel(a?.name)),
        ...(Array.isArray(dc?.creators) ? dc.creators.map((c) => normalizeAuthorLabel(c)) : []),
      ]);
      // Syndicated Atom entries use their source feed byline before the enclosing feed default.
      const hasExplicitAuthorship =
        entryAuthorsRaw.length > 0 || (Array.isArray(dc?.creators) && dc.creators.length > 0) || sourceAuthors.length > 0;
      const authors =
        explicitAuthors.length > 0
          ? explicitAuthors
          : sourceAuthors.length > 0
            ? sourceAuthors
            : [...feedAuthorNames];
      for (const a of authors) distinctAuthorSet.add(a.toLowerCase());
      if (!project && entries.length >= maxEntries) continue;

      const entryTitle = stripHtmlToPlainText(extractTextValue(entry.title));
      if (!entryTitle) continue;

      const links = Array.isArray(entry.links) ? (entry.links as Array<Record<string, unknown>>) : [];
      let entryUrl: string | null = null;
      let fallbackUrl: string | null = null;
      const enclosures: CanonicalFeedEnclosure[] = [];

      for (const link of links) {
        const href = typeof link.href === "string" ? link.href : null;
        if (!href) continue;
        const rel = String(link.rel || "alternate").toLowerCase();
        const resolved = resolveFeedUrl(href, entryBase);
        if (!resolved) continue;
        if (rel === "enclosure") {
          enclosures.push({
            url: resolved,
            type: typeof link.type === "string" ? link.type : null,
            length: typeof link.length === "number" ? link.length : null,
          });
        } else if (rel === "alternate" && !entryUrl) {
          entryUrl = resolved;
        } else if (!fallbackUrl && rel !== "self" && rel !== "replies" && rel !== "via") {
          fallbackUrl = resolved;
        }
      }

      if (!entryUrl) {
        entryUrl = fallbackUrl || resolveFeedUrl(entry.id, entryBase);
      }
      if (!entryUrl) continue;

      const urlKey = feedEntryIdentity(entryUrl);
      if (seenUrlKeys?.has(urlKey)) continue;
      seenUrlKeys?.add(urlKey);

      const contentHtml = extractTextValue(entry.content);
      const summaryHtml = extractTextValue(entry.summary);
      const contentText = contentHtml ? stripHtmlToPlainText(contentHtml) : null;
      const atomSummary = entry.summary;
      const atomSummaryType =
        atomSummary && typeof atomSummary === "object" && "type" in atomSummary && typeof atomSummary.type === "string"
          ? atomSummary.type.toLowerCase()
          : "";
      const isAtomHtmlSummary = atomSummaryType === "html" || atomSummaryType === "xhtml";
      const parsedSummary =
        summaryHtml && isAtomHtmlSummary ? extractHtmlSummaryTextAndSpans(summaryHtml, entryBase) : null;
      const summaryText = parsedSummary ? parsedSummary.text : summaryHtml ? stripHtmlToPlainText(summaryHtml) : null;
      const { hasFullContent, completeness } = classifyBodyCompleteness(contentHtml, contentText, summaryText);
      const summaryRichSpans =
        completeness === "summary_only" && parsedSummary ? parsedSummary.spans : [];

      const media = entry.media as Record<string, unknown> | undefined;
      appendMediaNamespacePlaybackEnclosures(media, entryBase, enclosures);
      const coverImageUrl =
        resolveMediaNamespaceCover(media, entryBase) ||
        enclosures.find((e) => isImageUrlOrMime(e.url, e.type))?.url ||
        extractFirstEditorialImageFromHtml(contentHtml, entryUrl) ||
        extractFirstEditorialImageFromHtml(summaryHtml, entryUrl);

      const categories = Array.isArray(entry.categories)
        ? dedupeStrings(
            (entry.categories as Array<Record<string, unknown>>).map((c) =>
              typeof c?.label === "string" ? c.label : typeof c?.term === "string" ? c.term : null
            )
          )
        : [];

      emit({
        guid: typeof entry.id === "string" && entry.id.trim() ? entry.id.trim() : null,
        url: entryUrl,
        title: entryTitle,
        published_at: normalizeIsoDate(entry.published || entry.updated || dc?.dates?.[0]),
        updated_at: normalizeIsoDate(entry.updated),
        authors,
        primary_author: authors[0] || null,
        has_explicit_authorship: hasExplicitAuthorship,
        summary_html: summaryHtml,
        summary_text: summaryText,
        ...(summaryRichSpans.length ? { summary_rich_spans: summaryRichSpans } : {}),
        content_html: contentHtml,
        content_text: contentText,
        has_full_content: hasFullContent,
        body_completeness: completeness,
        source_name: title,
        cover_image_url: coverImageUrl,
        enclosures,
        podcast: null,
        categories,
      });
    }

    return {
      parser_version: FEED_PARSER_VERSION,
      format: "atom",
      ...(options.includeGenerator ? { generator: extractTextValue((feed.generator as { text?: string } | undefined)?.text) } : {}),
      feed_url: feedUrl,
      base_url: baseUrl,
      title,
      description,
      site_url: siteUrl,
      avatar_url: avatarUrl,
      author_name: authorName,
      next_page_url: nextPageUrl,
      distinct_authors: Array.from(distinctAuthorSet),
      entries,
    };
  }

  // RSS 2.0 or RDF (RSS 1.0)
  const xmlMeta = feed.xml as { base?: string } | undefined;
  const baseUrl = resolveFeedUrl(xmlMeta?.base, feedUrl) || feedUrl;
  const title = stripHtmlToPlainText(extractTextValue(feed.title)) || null;
  const itunesFeed = feed.itunes as { summary?: string; subtitle?: string; author?: string; image?: string } | undefined;
  const description =
    stripHtmlToPlainText(extractTextValue(feed.description) || itunesFeed?.summary || itunesFeed?.subtitle) || null;
  const siteUrl = resolveFeedUrl(feed.link, baseUrl);
  const feedImage = feed.image as { url?: string; width?: number; height?: number } | undefined;
  const feedImageSmall =
    feedImage &&
    typeof feedImage.width === "number" &&
    typeof feedImage.height === "number" &&
    feedImage.width <= 32 &&
    feedImage.height <= 32;
  const avatarUrl =
    resolveFeedUrl(itunesFeed?.image, baseUrl) ||
    (!feedImageSmall ? resolveFeedUrl(feedImage?.url, baseUrl) : null) ||
    null;

  const dcFeed = feed.dc as { creators?: string[] } | undefined;
  // RSS managingEditor is editorial contact metadata, not evidence that they wrote each item.
  const authorName =
    normalizeAuthorLabel(itunesFeed?.author) ||
    normalizeAuthorLabel(dcFeed?.creators?.[0]) ||
    null;
  const copyrightName = normalizeAuthorLabel(
    (extractTextValue(feed.copyright) || "")
      .replace(/[©℗]/g, " ")
      .replace(/\bcopyright\b/gi, " ")
      .replace(/\b(?:19|20)\d{2}\b/g, " ")
      .replace(/\s+/g, " ")
  );
  const channelIdentityNames = dedupeStrings([authorName, copyrightName]);

  const atomFeedLinks = (feed.atom as { links?: Array<Record<string, unknown>> } | undefined)?.links || [];
  const nextAtomLink = atomFeedLinks.find((l) => String(l.rel || "").toLowerCase() === "next");
  const nextPageUrl = resolveFeedUrl(nextAtomLink?.href, baseUrl);

  const rawItems = Array.isArray(feed.items) ? feed.items : [];
  options.onRawEntryCount?.(rawItems.length);
  for (const rawItem of rawItems) {
    if (!rawItem || typeof rawItem !== "object") continue;
    const item = rawItem as Record<string, unknown>;
    const dc = item.dc as { creators?: string[]; dates?: string[] } | undefined;
    const itunes = item.itunes as {
      author?: string;
      image?: string;
      duration?: string | number;
      season?: number;
      episode?: number;
      summary?: string;
    } | undefined;
    const podcastNs = item.podcast as {
      transcripts?: Array<{ url?: string; type?: string }>;
    } | undefined;
    const itemAuthorsRaw = Array.isArray(item.authors)
      ? item.authors
      : item.author
        ? [item.author]
        : [];

    const authors = dedupeStrings([
      ...(Array.isArray(dc?.creators) ? dc.creators.map((c) => normalizeAuthorLabel(c)) : []),
      ...itemAuthorsRaw.map((a) =>
        typeof a === "string"
          ? normalizeAuthorLabel(a)
          : a && typeof a === "object"
            ? normalizeAuthorLabel((a as { name?: string }).name)
            : null
      ),
      normalizeAuthorLabel(itunes?.author),
    ]);
    for (const a of authors) distinctAuthorSet.add(a.toLowerCase());
    if (!project && entries.length >= maxEntries) continue;

    const itemTitle = stripHtmlToPlainText(extractTextValue(item.title));
    if (!itemTitle) continue;

    const guidObj = item.guid as { value?: string; isPermaLink?: boolean } | string | undefined;
    const guidValue = typeof guidObj === "string" ? guidObj.trim() : (guidObj?.value || "").trim();
    const rdfAbout = (item.rdf as { about?: string } | undefined)?.about;
    const rawLink =
      (typeof item.link === "string" ? item.link : null) ||
      (rdfAbout || null) ||
      (guidValue.startsWith("http://") || guidValue.startsWith("https://") ? guidValue : null);
    const entryUrl = resolveFeedUrl(rawLink, baseUrl);
    if (!entryUrl) continue;

    const urlKey = feedEntryIdentity(entryUrl);
    if (seenUrlKeys?.has(urlKey)) continue;
    seenUrlKeys?.add(urlKey);

    const contentNs = item.content as { encoded?: string } | undefined;
    const rawContentHtml =
      typeof contentNs?.encoded === "string" && contentNs.encoded.trim() ? contentNs.encoded.trim() : null;
    const summaryHtml = extractTextValue(item.description) || (itunes?.summary ? itunes.summary.trim() : null);
    const parsedSummary = summaryHtml ? extractHtmlSummaryTextAndSpans(summaryHtml, entryUrl) : null;
    const summaryText = parsedSummary ? parsedSummary.text : null;
    const promotedDescription =
      !rawContentHtml && shouldPromoteRssDescriptionToContent(summaryHtml, summaryText) ? summaryHtml : null;
    const contentHtml = rawContentHtml ?? promotedDescription;
    const contentText = contentHtml
      ? promotedDescription
        ? summaryText
        : stripHtmlToPlainText(contentHtml)
      : null;
    const { hasFullContent, completeness } = classifyBodyCompleteness(contentHtml, contentText, summaryText);
    const summaryRichSpans =
      completeness === "summary_only" && parsedSummary ? parsedSummary.spans : [];

    const enclosures: CanonicalFeedEnclosure[] = [];
    const rawEnclosures = Array.isArray(item.enclosures)
      ? item.enclosures
      : item.enclosure
        ? [item.enclosure]
        : [];
    for (const enc of rawEnclosures) {
      if (!enc || typeof enc !== "object") continue;
      const e = enc as Record<string, unknown>;
      const eUrl = resolveFeedUrl(e.url, baseUrl);
      if (!eUrl) continue;
      enclosures.push({
        url: eUrl,
        type: typeof e.type === "string" ? e.type : null,
        length: typeof e.length === "number" ? e.length : null,
      });
    }

    const media = item.media as Record<string, unknown> | undefined;
    appendMediaNamespacePlaybackEnclosures(media, baseUrl, enclosures);
    const coverImageUrl =
      resolveMediaNamespaceCover(media, baseUrl) ||
      enclosures.find((e) => isImageUrlOrMime(e.url, e.type))?.url ||
      resolveFeedUrl(itunes?.image, baseUrl) ||
      extractFirstEditorialImageFromHtml(contentHtml, entryUrl) ||
      extractFirstEditorialImageFromHtml(summaryHtml, entryUrl);

    const audioEnclosure = enclosures.find((e) => isAudioUrlOrMime(e.url, e.type));
    const bestTranscript = selectBestPodcastTranscript(podcastNs?.transcripts, baseUrl);
    const transcriptUrl = bestTranscript?.url ?? null;
    const podcast: CanonicalPodcastMeta | null =
      audioEnclosure || transcriptUrl || itunes?.duration !== undefined
        ? {
            audio_url: audioEnclosure?.url ?? null,
            duration: itunes?.duration !== undefined ? String(itunes.duration) : null,
            transcript_url: transcriptUrl,
            transcript_type: bestTranscript?.type ?? null,
            season: typeof itunes?.season === "number" ? itunes.season : null,
            episode: typeof itunes?.episode === "number" ? itunes.episode : null,
          }
        : null;

    const sourceObj = item.source as { title?: string; value?: string; url?: string } | string | undefined;
    const sourceName =
      stripHtmlToPlainText(
        typeof sourceObj === "string" ? sourceObj : sourceObj?.title || sourceObj?.value || ""
      ) || title;
    const sourceUrl =
      typeof sourceObj === "object" && typeof sourceObj?.url === "string" && sourceObj.url.startsWith("http")
        ? sourceObj.url
        : null;

    const categories = Array.isArray(item.categories)
      ? dedupeStrings(
          (item.categories as Array<unknown>).map((c) =>
            typeof c === "string"
              ? c
              : c && typeof c === "object"
                ? extractTextValue((c as { name?: string; value?: string }).name || (c as { value?: string }).value)
                : null
          )
        )
      : [];

    const hasExplicitAuthorship =
      itemAuthorsRaw.length > 0 || (Array.isArray(dc?.creators) && dc.creators.length > 0) || Boolean(normalizeAuthorLabel(itunes?.author));

    emit({
      guid: guidValue || rdfAbout || null,
      url: entryUrl,
      title: itemTitle,
      published_at: normalizeIsoDate(item.pubDate || dc?.dates?.[0]),
      updated_at: null,
      authors,
      primary_author: authors[0] || authorName,
      has_explicit_authorship: hasExplicitAuthorship,
      summary_html: summaryHtml,
      summary_text: summaryText,
      ...(summaryRichSpans.length ? { summary_rich_spans: summaryRichSpans } : {}),
      content_html: contentHtml,
      content_text: contentText,
      has_full_content: hasFullContent,
      body_completeness: completeness,
      source_name: sourceName,
      source_url: sourceUrl,
      cover_image_url: coverImageUrl,
      enclosures,
      podcast,
      categories,
    });
  }

  return {
    parser_version: FEED_PARSER_VERSION,
    format,
    ...(options.includeGenerator ? { generator: extractTextValue(feed.generator) } : {}),
    feed_url: feedUrl,
    base_url: baseUrl,
    title,
    description,
    site_url: siteUrl,
    avatar_url: avatarUrl,
    author_name: authorName,
    channel_identity_names: channelIdentityNames,
    next_page_url: nextPageUrl,
    distinct_authors: Array.from(distinctAuthorSet),
    entries,
  };
}
