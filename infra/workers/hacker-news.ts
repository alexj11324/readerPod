/**
 * Hacker News Dual-Core Reader — Cloudflare Edge Worker Module.
 *
 * Clean-room implementation providing:
 *   - GET  /v1/hn/lookup?url=<url>&hn_id=<optional_id>
 *   - POST /v1/hn/digest
 *   - POST /v1/hn/translate-comments
 *
 * Uses Algolia's free official Hacker News API (`hn.algolia.com`), Zone A R2
 * caching (`cache/hn/v1/*`), and ReaderPod's Cloudflare AI Gateway + Zod
 * structured output pipeline (`ai` SDK + `createReaderPodLanguageModel`).
 */

import { generateText, Output } from "ai";
import { z } from "zod";
import {
  createReaderPodLanguageModel,
  normalizeAIGatewayModelId,
  type ReaderPodAIEnv,
} from "./ai/provider";
import { scheduleR2Write, sha256Hex } from "./r2-cache";
import {
  HN_COMMENT_TRANSLATION_PROMPT_VERSION,
  HN_DIGEST_PROMPT_VERSION,
  NO_TRANSLATION_NEEDED_SENTINEL,
  buildHNCommentTranslationSystemInstruction,
  buildHNCommentTranslationUserPrompt,
  buildHNDigestSystemInstruction,
  buildHNDigestUserPrompt,
} from "./prompts";

// MARK: - Constants

const ALGOLIA_BASE_URL = "https://hn.algolia.com/api/v1";
const ALGOLIA_TIMEOUT_MS = 8_000;
const AI_TIMEOUT_MS = 45_000;

export const HN_ITEM_CACHE_TTL_MS = 30 * 60 * 1000; // 30 minutes
export const HN_URL_CACHE_TTL_MS = 30 * 60 * 1000; // 30 minutes
export const HN_DIGEST_CACHE_TTL_MS = 6 * 60 * 60 * 1000; // 6 hours
export const HN_TRANSLATION_CACHE_TTL_MS = 24 * 60 * 60 * 1000; // 24 hours

export const HN_REVERSE_MIN_POINTS = 15;
export const HN_REVERSE_MIN_COMMENTS = 8;
export const HN_MAX_COMMENTS = 40;
export const HN_MAX_DEPTH = 3;
export const HN_MAX_TRANSLATE_BATCH = 25;

const MAX_CHILDREN_BY_DEPTH: Readonly<Record<number, number>> = {
  0: 6,
  1: 3,
  2: 2,
  3: 0,
};

const TRACKING_QUERY_PARAMS = new Set([
  "traffic_source",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
  "utm_id",
  "utm_reader",
  "ref",
  "ref_src",
  "src",
  "source",
  "fbclid",
  "gclid",
  "dclid",
  "mc_cid",
  "mc_eid",
  "s",
  "si",
  "share",
  "feature",
  "igsh",
  "ved",
  "usg",
  "gi",
]);

const HN_AI_PROVIDER_OPTIONS = {
  cloudflareAiGateway: {
    reasoningEffort: "low",
  },
} as const;

// MARK: - Environment & Wire DTOs

export interface HackerNewsEnv extends ReaderPodAIEnv {
  CONTENT_BUCKET?: R2Bucket;
}

export interface HNStoryDTO {
  id: number;
  title: string;
  url: string | null;
  hn_url: string;
  author: string;
  points: number;
  num_comments: number;
  created_at: string;
}

export interface HNCommentDTO {
  id: number;
  parent_id: number | null;
  author: string;
  text: string;
  created_at: string;
  depth: number;
  children_count: number;
}

export interface HNDiscussionLookupResponse {
  found: boolean;
  story: HNStoryDTO | null;
  comments: HNCommentDTO[];
  cached?: boolean;
}

export interface HNDebatePointDTO {
  topic: string;
  pro: string;
  con: string;
  cited_comment_ids: number[];
}

export interface HNNotableInsightDTO {
  text: string;
  author: string;
  comment_id: number;
}

export interface HNDiscussionDigestDTO {
  hn_id: number;
  target_lang: string;
  overview: string;
  consensus: string[];
  debates: HNDebatePointDTO[];
  notable_insights: HNNotableInsightDTO[];
  provider_model: string;
  prompt_version: string;
  cached: boolean;
  generated_at: string;
}

export interface HNCommentTranslationResponse {
  hn_id: number;
  target_lang: string;
  translations: Record<string, string>;
  cached_count: number;
  translated_count: number;
  provider_model?: string;
}

// MARK: - Zod Structured Output Schemas

export const HNDiscussionDigestOutputSchema = z.object({
  overview: z
    .string()
    .min(10)
    .max(600)
    .describe("Crisp 1-2 sentence summary of the overall HN community reaction."),
  consensus: z
    .array(z.string().min(4).max(300))
    .min(1)
    .max(4)
    .describe("2-4 key points the community broadly agrees on."),
  debates: z
    .array(
      z.object({
        topic: z.string().min(2).max(160),
        pro: z.string().min(4).max(400),
        con: z.string().min(4).max(400),
        cited_comment_ids: z.array(z.number().int().positive()).max(5),
      })
    )
    .max(3)
    .describe("1-3 main disagreements or counterarguments grounded in real comment IDs."),
  notable_insights: z
    .array(
      z.object({
        text: z.string().min(6).max(400),
        author: z.string().min(1).max(80),
        comment_id: z.number().int().positive(),
      })
    )
    .max(4)
    .describe("2-4 high-signal firsthand experiences or technical gems grounded in real comment IDs."),
});

export type HNDiscussionDigestModelOutput = z.infer<typeof HNDiscussionDigestOutputSchema>;

export const HNCommentTranslationItemSchema = z.object({
  comment_id: z.number().int().positive(),
  translated_text: z.string().min(1),
});

export type HNCommentTranslationItem = z.infer<typeof HNCommentTranslationItemSchema>;

// MARK: - Internal Algolia & Cache Shapes

interface AlgoliaSearchHit {
  objectID?: string;
  story_id?: number | null;
  title?: string | null;
  url?: string | null;
  author?: string | null;
  points?: number | null;
  num_comments?: number | null;
  created_at?: string | null;
}

interface AlgoliaSearchResponse {
  hits?: AlgoliaSearchHit[];
}

interface AlgoliaItemNode {
  id?: number;
  type?: string | null;
  title?: string | null;
  url?: string | null;
  author?: string | null;
  text?: string | null;
  points?: number | null;
  parent_id?: number | null;
  created_at?: string | null;
  created_at_i?: number | null;
  children?: AlgoliaItemNode[];
}

interface CachedHNItemRecord {
  cached_at: string;
  story: HNStoryDTO;
  comments: HNCommentDTO[];
}

interface CachedHNUrlRecord {
  cached_at: string;
  found: boolean;
  hn_id: number | null;
  num_comments?: number;
  points?: number;
}

interface CachedHNDigestRecord {
  cached_at: string;
  digest: Omit<HNDiscussionDigestDTO, "cached">;
}

interface CachedHNTranslationsRecord {
  hn_id: number;
  target_lang: string;
  prompt_version: string;
  updated_at: string;
  translations: Record<string, string>;
}

// MARK: - URL Canonicalization & Direct HN Detection

export interface CanonicalLookupUrl {
  canonicalUrl: string;
  host: string;
  path: string;
  significantQuery: string;
  cacheKey: string;
}

function normalizeHostForMatching(rawHost: string): string {
  const lower = rawHost.trim().toLowerCase().replace(/\.+$/, "");
  return lower.startsWith("www.") ? lower.slice(4) : lower;
}

function normalizePathForMatching(rawPath: string): string {
  if (!rawPath || rawPath === "/") return "/";
  const trimmed = rawPath.replace(/\/+$/, "");
  return trimmed.length > 0 ? trimmed : "/";
}

export function extractHackerNewsItemId(rawUrl: string): number | null {
  try {
    const parsed = new URL(rawUrl.trim());
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    const host = normalizeHostForMatching(parsed.hostname);
    if (host !== "news.ycombinator.com") return null;
    const path = normalizePathForMatching(parsed.pathname);
    if (path !== "/item") return null;
    const idParam = (parsed.searchParams.get("id") || "").trim();
    if (!/^\d{1,12}$/.test(idParam)) return null;
    const numericId = Number.parseInt(idParam, 10);
    return Number.isSafeInteger(numericId) && numericId > 0 ? numericId : null;
  } catch {
    return null;
  }
}

export function canonicalizeLookupUrl(rawUrl: string): CanonicalLookupUrl | null {
  try {
    const trimmed = rawUrl.trim();
    if (!trimmed || trimmed.length > 2048) return null;
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    if (!parsed.hostname || !parsed.hostname.includes(".")) return null;

    const host = normalizeHostForMatching(parsed.hostname);
    if (!host || host === "localhost" || /^[\d.]+$/.test(host)) return null;

    const path = normalizePathForMatching(parsed.pathname);
    const retained: Array<[string, string]> = [];
    for (const [key, value] of parsed.searchParams.entries()) {
      const lowerKey = key.toLowerCase();
      if (lowerKey.startsWith("utm_") || TRACKING_QUERY_PARAMS.has(lowerKey) || value === "") {
        continue;
      }
      retained.push([key, value]);
    }
    retained.sort(([aKey, aVal], [bKey, bVal]) => {
      if (aKey !== bKey) return aKey < bKey ? -1 : 1;
      return aVal < bVal ? -1 : aVal > bVal ? 1 : 0;
    });

    const queryParams = new URLSearchParams();
    for (const [key, value] of retained) {
      queryParams.append(key, value);
    }
    const queryString = queryParams.toString();
    const significantQuery = queryString ? `?${queryString}` : "";
    const canonicalUrl = `https://${host}${path === "/" ? "" : path}${significantQuery}`;
    const cacheKey = `${host}${path}${significantQuery}`;

    return {
      canonicalUrl,
      host,
      path,
      significantQuery,
      cacheKey,
    };
  } catch {
    return null;
  }
}

export function urlsMatchForHackerNews(articleUrl: string, candidateUrl: string): boolean {
  const a = canonicalizeLookupUrl(articleUrl);
  const b = canonicalizeLookupUrl(candidateUrl);
  if (!a || !b) return false;
  return a.host === b.host && a.path === b.path && a.significantQuery === b.significantQuery;
}

// MARK: - Clean-Room HTML Entity & Tag Sanitizer

const NAMED_HTML_ENTITIES: Readonly<Record<string, string>> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
  ndash: "–",
  mdash: "—",
  hellip: "…",
  lsquo: "‘",
  rsquo: "’",
  ldquo: "“",
  rdquo: "”",
};

export function decodeHtmlEntities(input: string): string {
  return input.replace(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);/g, (match, entity: string) => {
    if (entity.startsWith("#x") || entity.startsWith("#X")) {
      const code = Number.parseInt(entity.slice(2), 16);
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
        try {
          return String.fromCodePoint(code);
        } catch {
          return match;
        }
      }
      return match;
    }
    if (entity.startsWith("#")) {
      const code = Number.parseInt(entity.slice(1), 10);
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff) {
        try {
          return String.fromCodePoint(code);
        } catch {
          return match;
        }
      }
      return match;
    }
    const named = NAMED_HTML_ENTITIES[entity.toLowerCase()];
    return named !== undefined ? named : match;
  });
}

function stripExecutableBlocks(html: string): string {
  let current = html;
  for (let pass = 0; pass < 8; pass += 1) {
    const next = current
      .replace(/<script\b[^>]*>[\s\S]*?(?:<\/script\b[^>]*>|$)/gi, "")
      .replace(/<style\b[^>]*>[\s\S]*?(?:<\/style\b[^>]*>|$)/gi, "");
    if (next === current) break;
    current = next;
  }
  return current;
}

function stripTags(html: string): string {
  let current = stripExecutableBlocks(html);
  for (let pass = 0; pass < 8; pass += 1) {
    const next = stripExecutableBlocks(current)
      .replace(/<[^>]+>/g, "")
      .replace(/<\/?[a-zA-Z][^>]*$/g, "");
    if (next === current) break;
    current = next;
  }
  return current;
}

function isUnsafeHrefScheme(href: string): boolean {
  const normalized = href.replace(/[\u0000-\u001f\s]+/g, "").toLowerCase();
  return (
    normalized.startsWith("javascript:") ||
    normalized.startsWith("vbscript:") ||
    normalized.startsWith("data:")
  );
}

function formatAnchorTag(hrefRaw: string, innerHtml: string): string {
  const href = decodeHtmlEntities(hrefRaw).trim();
  const label = decodeHtmlEntities(stripTags(innerHtml)).trim();
  if (!href || isUnsafeHrefScheme(href)) return label;
  if (!label) return href;

  // HN auto-links raw URLs and truncates the display label with "...".
  const labelLooksLikeUrl =
    /^https?:\/\//i.test(label) ||
    label.endsWith("...") ||
    label.endsWith("…") ||
    href.toLowerCase().includes(label.toLowerCase().replace(/\.{3}$|…$/, ""));
  if (labelLooksLikeUrl) {
    return href;
  }
  return `${label} (${href})`;
}

export function sanitizeHNCommentHtml(rawHtml: string | null | undefined): string {
  if (!rawHtml) return "";

  // Strip raw <script> and <style> elements before extracting code/link spans.
  const preCleaned = stripExecutableBlocks(rawHtml);

  // Extract fenced <pre><code> blocks first so inner code whitespace and operators stay pristine.
  const codeBlocks: string[] = [];
  let working = preCleaned.replace(
    /<pre\b[^>]*>\s*<code\b[^>]*>([\s\S]*?)<\/code>\s*<\/pre>/gi,
    (_match, codeInner: string) => {
      const cleanedCode = decodeHtmlEntities(stripTags(codeInner)).replace(/\r\n/g, "\n").trim();
      const token = `\u0000HNCODEBLOCK${codeBlocks.length}\u0000`;
      codeBlocks.push(cleanedCode ? `\n\n\`\`\`\n${cleanedCode}\n\`\`\`\n\n` : "\n\n");
      return token;
    }
  );

  // Convert standalone <pre> blocks as well.
  working = working.replace(/<pre\b[^>]*>([\s\S]*?)<\/pre>/gi, (_match, preInner: string) => {
    const cleanedCode = decodeHtmlEntities(stripTags(preInner)).replace(/\r\n/g, "\n").trim();
    const token = `\u0000HNCODEBLOCK${codeBlocks.length}\u0000`;
    codeBlocks.push(cleanedCode ? `\n\n\`\`\`\n${cleanedCode}\n\`\`\`\n\n` : "\n\n");
    return token;
  });

  // Inline <code> spans.
  working = working.replace(/<code\b[^>]*>([\s\S]*?)<\/code>/gi, (_match, codeInner: string) => {
    const cleaned = decodeHtmlEntities(stripTags(codeInner)).replace(/\s+/g, " ").trim();
    return cleaned ? `\`${cleaned}\`` : "";
  });

  // Anchors: recover full href when HN truncated the visible URL.
  working = working.replace(
    /<a\b[^>]*href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>([\s\S]*?)<\/a>/gi,
    (_match, doubleHref: string | undefined, singleHref: string | undefined, bareHref: string | undefined, inner: string) => {
      const href = doubleHref ?? singleHref ?? bareHref ?? "";
      return formatAnchorTag(href, inner);
    }
  );

  // Paragraph and line breaks.
  working = working
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<\/p>/gi, "\n\n")
    .replace(/<p\b[^>]*>/gi, "\n\n");

  // Remove any remaining tags cleanly (fixed-point), decode entities, and neutralize
  // any entity-decoded executable HTML tags outside code blocks.
  working = decodeHtmlEntities(stripTags(working));
  working = stripExecutableBlocks(working).replace(
    /<\/?(?:script|style|iframe|object|embed|svg)\b[^>]*>?/gi,
    ""
  );

  // Restore fenced code blocks.
  working = working.replace(/\u0000HNCODEBLOCK(\d+)\u0000/g, (_match, idxStr: string) => {
    const idx = Number.parseInt(idxStr, 10);
    return codeBlocks[idx] ?? "";
  });

  // Clean whitespace per line while preserving indentation inside fenced code blocks.
  const lines = working.replace(/\r\n/g, "\n").split("\n");
  let insideFence = false;
  const normalizedLines: string[] = [];
  for (const rawLine of lines) {
    const trimmed = rawLine.trim();
    if (trimmed === "```") {
      insideFence = !insideFence;
      normalizedLines.push("```");
      continue;
    }
    if (insideFence) {
      normalizedLines.push(rawLine.replace(/[ \t]+$/, ""));
    } else {
      normalizedLines.push(rawLine.replace(/[ \t]+/g, " ").trim());
    }
  }

  return normalizedLines
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

// MARK: - Comment Tree Flattening & High-Signal Capping

interface SanitizedTreeNode {
  id: number;
  parentId: number | null;
  author: string;
  text: string;
  createdAt: string;
  depth: number;
  children: SanitizedTreeNode[];
  subtreeCount: number;
  signalScore: number;
}

function isoTimestampFromAlgolia(node: { created_at?: string | null; created_at_i?: number | null }): string {
  if (typeof node.created_at === "string" && node.created_at.trim().length > 0) {
    const parsed = Date.parse(node.created_at);
    if (Number.isFinite(parsed)) {
      return new Date(parsed).toISOString();
    }
  }
  if (typeof node.created_at_i === "number" && Number.isFinite(node.created_at_i) && node.created_at_i > 0) {
    return new Date(node.created_at_i * 1000).toISOString();
  }
  return new Date().toISOString();
}

function buildSanitizedTree(
  rawChildren: readonly AlgoliaItemNode[] | undefined,
  parentId: number,
  depth: number
): { nodes: SanitizedTreeNode[]; totalValidCount: number } {
  if (!Array.isArray(rawChildren) || rawChildren.length === 0) {
    return { nodes: [], totalValidCount: 0 };
  }

  let totalValidCount = 0;
  const nodes: SanitizedTreeNode[] = [];

  for (const child of rawChildren) {
    if (!child || typeof child.id !== "number" || !Number.isSafeInteger(child.id) || child.id <= 0) {
      continue;
    }

    const author = typeof child.author === "string" ? child.author.trim() : "";
    const text = sanitizeHNCommentHtml(child.text);
    const isDeleted =
      !author ||
      !text ||
      text === "[deleted]" ||
      text === "[dead]" ||
      text === "[flagged]";

    const nested = buildSanitizedTree(child.children, child.id, depth + 1);
    totalValidCount += nested.totalValidCount;

    if (isDeleted) {
      continue;
    }
    totalValidCount += 1;

    if (depth <= HN_MAX_DEPTH) {
      const keptChildren = depth < HN_MAX_DEPTH ? nested.nodes : [];
      const subtreeCount = nested.totalValidCount;
      const substantiveBonus = Math.min(text.length, 600) / 100;
      const signalScore = subtreeCount * 10 + substantiveBonus;

      nodes.push({
        id: child.id,
        parentId,
        author,
        text,
        createdAt: isoTimestampFromAlgolia(child),
        depth,
        children: keptChildren,
        subtreeCount,
        signalScore,
      });
    }
  }

  // Highest-signal comments first; tie-break deterministically by earlier comment ID.
  nodes.sort((a, b) => {
    if (b.signalScore !== a.signalScore) return b.signalScore - a.signalScore;
    return a.id - b.id;
  });

  return { nodes, totalValidCount };
}

export function flattenAndCapHNComments(
  rootId: number,
  rawChildren: readonly AlgoliaItemNode[] | undefined,
  maxComments: number = HN_MAX_COMMENTS
): { comments: HNCommentDTO[]; totalValidComments: number } {
  const { nodes: topLevelNodes, totalValidCount } = buildSanitizedTree(rawChildren, rootId, 0);
  const flattened: HNCommentDTO[] = [];
  const includedChildrenCount = new Map<number, number>();

  const visit = (node: SanitizedTreeNode) => {
    if (flattened.length >= maxComments) return;
    flattened.push({
      id: node.id,
      parent_id: node.parentId,
      author: node.author,
      text: node.text,
      created_at: node.createdAt,
      depth: node.depth,
      children_count: 0,
    });
    if (node.parentId !== null && node.depth > 0) {
      includedChildrenCount.set(node.parentId, (includedChildrenCount.get(node.parentId) ?? 0) + 1);
    }

    const childBudget = MAX_CHILDREN_BY_DEPTH[node.depth] ?? 0;
    if (childBudget <= 0 || node.depth >= HN_MAX_DEPTH) return;

    let added = 0;
    for (const child of node.children) {
      if (flattened.length >= maxComments || added >= childBudget) break;
      visit(child);
      added += 1;
    }
  };

  for (const topNode of topLevelNodes) {
    if (flattened.length >= maxComments) break;
    visit(topNode);
  }

  for (const comment of flattened) {
    comment.children_count = includedChildrenCount.get(comment.id) ?? 0;
  }

  return { comments: flattened, totalValidComments: totalValidCount };
}

// MARK: - Grounding Filter (Zero Fabricated Comment IDs)

export function groundHNDigestOutput(
  raw: HNDiscussionDigestModelOutput,
  comments: readonly HNCommentDTO[]
): Pick<HNDiscussionDigestDTO, "overview" | "consensus" | "debates" | "notable_insights"> {
  const commentById = new Map<number, HNCommentDTO>(comments.map((comment) => [comment.id, comment]));

  const overview = raw.overview.trim();

  const consensus: string[] = [];
  const seenConsensus = new Set<string>();
  for (const point of raw.consensus) {
    const cleaned = point.replace(/\s+/g, " ").trim();
    const key = cleaned.toLowerCase();
    if (cleaned.length < 4 || seenConsensus.has(key) || consensus.length >= 4) continue;
    seenConsensus.add(key);
    consensus.push(cleaned);
  }

  const debates: HNDebatePointDTO[] = [];
  for (const debate of raw.debates) {
    const topic = debate.topic.replace(/\s+/g, " ").trim();
    const pro = debate.pro.replace(/\s+/g, " ").trim();
    const con = debate.con.replace(/\s+/g, " ").trim();
    if (!topic || !pro || !con || debates.length >= 3) continue;

    const citedIds: number[] = [];
    const seenCited = new Set<number>();
    for (const candidateId of debate.cited_comment_ids) {
      if (
        Number.isSafeInteger(candidateId) &&
        commentById.has(candidateId) &&
        !seenCited.has(candidateId) &&
        citedIds.length < 5
      ) {
        seenCited.add(candidateId);
        citedIds.push(candidateId);
      }
    }

    debates.push({
      topic,
      pro,
      con,
      cited_comment_ids: citedIds,
    });
  }

  const notableInsights: HNNotableInsightDTO[] = [];
  const seenInsightIds = new Set<number>();
  for (const insight of raw.notable_insights) {
    const matchedComment = commentById.get(insight.comment_id);
    if (!matchedComment || seenInsightIds.has(matchedComment.id) || notableInsights.length >= 4) {
      continue;
    }
    const text = insight.text.replace(/\s+/g, " ").trim();
    if (text.length < 6) continue;
    seenInsightIds.add(matchedComment.id);
    notableInsights.push({
      text,
      author: matchedComment.author,
      comment_id: matchedComment.id,
    });
  }

  return {
    overview,
    consensus,
    debates,
    notable_insights: notableInsights,
  };
}

// MARK: - R2 Cache Helpers

function isCacheFresh(cachedAtIso: string | undefined, ttlMs: number, nowMs: number = Date.now()): boolean {
  if (!cachedAtIso) return false;
  const parsed = Date.parse(cachedAtIso);
  if (!Number.isFinite(parsed)) return false;
  return nowMs - parsed < ttlMs;
}

function sanitizeTargetLang(rawLang: unknown, fallback: string = "zh-Hans"): string {
  if (typeof rawLang !== "string") return fallback;
  const cleaned = rawLang.trim();
  if (!cleaned || !/^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$/.test(cleaned)) {
    return fallback;
  }
  return cleaned;
}

function itemCacheKey(hnId: number): string {
  return `cache/hn/v1/item-${hnId}.json`;
}

function urlCacheKey(urlHash: string): string {
  return `cache/hn/v1/url-${urlHash}.json`;
}

function digestCacheKey(hnId: number, targetLang: string): string {
  return `cache/hn/v1/digest-${hnId}-${targetLang}-${HN_DIGEST_PROMPT_VERSION}.json`;
}

function translationsCacheKey(hnId: number, targetLang: string): string {
  return `cache/hn/v1/translations-${hnId}-${targetLang}.json`;
}

async function readR2Json<T>(bucket: R2Bucket | undefined, key: string): Promise<T | null> {
  if (!bucket) return null;
  try {
    const obj = await bucket.get(key);
    if (!obj) return null;
    return (await obj.json()) as T;
  } catch {
    return null;
  }
}

async function writeR2Json(
  bucket: R2Bucket | undefined,
  ctx: Pick<ExecutionContext, "waitUntil"> | undefined,
  key: string,
  value: unknown
): Promise<void> {
  if (!bucket) return;
  await scheduleR2Write(
    ctx,
    bucket.put(key, JSON.stringify(value), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    })
  );
}

// MARK: - Algolia API Fetchers

async function fetchAlgoliaJson<T>(url: string): Promise<{ ok: true; data: T } | { ok: false; status: number }> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), ALGOLIA_TIMEOUT_MS);
  try {
    const response = await fetch(url, {
      method: "GET",
      headers: {
        Accept: "application/json",
        "User-Agent": "ReaderPod-Edge/1.0 (+https://getreaderpod.app)",
      },
      signal: controller.signal,
    });
    if (!response.ok) {
      return { ok: false, status: response.status };
    }
    const data = (await response.json()) as T;
    return { ok: true, data };
  } catch {
    return { ok: false, status: 502 };
  } finally {
    clearTimeout(timeout);
  }
}

interface LoadedHNItemResult {
  found: boolean;
  story: HNStoryDTO | null;
  comments: HNCommentDTO[];
  cached: boolean;
  upstreamError?: boolean;
}

async function loadHNItemById(
  hnId: number,
  env: HackerNewsEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">,
  fallbackCounts?: { numComments?: number; points?: number }
): Promise<LoadedHNItemResult> {
  const key = itemCacheKey(hnId);
  const cached = await readR2Json<CachedHNItemRecord>(env.CONTENT_BUCKET, key);
  if (cached && isCacheFresh(cached.cached_at, HN_ITEM_CACHE_TTL_MS) && cached.story) {
    return {
      found: true,
      story: cached.story,
      comments: Array.isArray(cached.comments) ? cached.comments : [],
      cached: true,
    };
  }

  const fetched = await fetchAlgoliaJson<AlgoliaItemNode>(`${ALGOLIA_BASE_URL}/items/${hnId}`);
  if (!fetched.ok) {
    if (fetched.status === 404) {
      return { found: false, story: null, comments: [], cached: false };
    }
    return { found: false, story: null, comments: [], cached: false, upstreamError: true };
  }

  const item = fetched.data;
  if (!item || typeof item.id !== "number" || item.id <= 0) {
    return { found: false, story: null, comments: [], cached: false };
  }
  const title = typeof item.title === "string" ? decodeHtmlEntities(item.title).trim() : "";
  if (!title) {
    return { found: false, story: null, comments: [], cached: false };
  }

  const { comments, totalValidComments } = flattenAndCapHNComments(item.id, item.children, HN_MAX_COMMENTS);
  const resolvedPoints = Math.max(
    typeof item.points === "number" && Number.isFinite(item.points) ? item.points : 0,
    fallbackCounts?.points ?? 0
  );
  const resolvedNumComments = Math.max(totalValidComments, fallbackCounts?.numComments ?? 0);

  const story: HNStoryDTO = {
    id: item.id,
    title,
    url: typeof item.url === "string" && item.url.trim().length > 0 ? item.url.trim() : null,
    hn_url: `https://news.ycombinator.com/item?id=${item.id}`,
    author: typeof item.author === "string" && item.author.trim().length > 0 ? item.author.trim() : "unknown",
    points: resolvedPoints,
    num_comments: resolvedNumComments,
    created_at: isoTimestampFromAlgolia(item),
  };

  const record: CachedHNItemRecord = {
    cached_at: new Date().toISOString(),
    story,
    comments,
  };
  await writeR2Json(env.CONTENT_BUCKET, ctx, key, record);

  return {
    found: true,
    story,
    comments,
    cached: false,
  };
}

function selectBestMatchingAlgoliaHit(
  articleUrl: string,
  hits: readonly AlgoliaSearchHit[] | undefined
): { id: number; points: number; numComments: number } | null {
  if (!Array.isArray(hits) || hits.length === 0) return null;

  const candidates: Array<{ id: number; points: number; numComments: number; rankScore: number }> = [];
  for (const hit of hits) {
    if (!hit || typeof hit.url !== "string" || !hit.url.trim()) continue;
    if (!urlsMatchForHackerNews(articleUrl, hit.url)) continue;

    const rawId = typeof hit.objectID === "string" ? hit.objectID.trim() : String(hit.story_id ?? "");
    if (!/^\d{1,12}$/.test(rawId)) continue;
    const id = Number.parseInt(rawId, 10);
    if (!Number.isSafeInteger(id) || id <= 0) continue;

    const points = typeof hit.points === "number" && Number.isFinite(hit.points) ? hit.points : 0;
    const numComments =
      typeof hit.num_comments === "number" && Number.isFinite(hit.num_comments) ? hit.num_comments : 0;

    if (points < HN_REVERSE_MIN_POINTS && numComments < HN_REVERSE_MIN_COMMENTS) {
      continue;
    }

    candidates.push({
      id,
      points,
      numComments,
      rankScore: numComments * 2 + points,
    });
  }

  if (candidates.length === 0) return null;

  candidates.sort((a, b) => {
    if (b.rankScore !== a.rankScore) return b.rankScore - a.rankScore;
    if (b.numComments !== a.numComments) return b.numComments - a.numComments;
    if (b.points !== a.points) return b.points - a.points;
    return b.id - a.id;
  });

  const best = candidates[0];
  return {
    id: best.id,
    points: best.points,
    numComments: best.numComments,
  };
}

// MARK: - Route Handlers

export async function handleHNLookup(
  request: Request,
  env: HackerNewsEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  const reqUrl = new URL(request.url);
  const rawHnId = (reqUrl.searchParams.get("hn_id") || "").trim();
  const rawUrl = (reqUrl.searchParams.get("url") || "").trim();

  let directHnId: number | null = null;
  if (rawHnId) {
    if (!/^\d{1,12}$/.test(rawHnId)) {
      return Response.json(
        { code: "INVALID_REQUEST", message: "hn_id must be a positive integer" },
        { status: 400 }
      );
    }
    directHnId = Number.parseInt(rawHnId, 10);
  } else if (rawUrl) {
    directHnId = extractHackerNewsItemId(rawUrl);
  }

  // Path 1: Direct HN item ID (either via ?hn_id= or ?url=https://news.ycombinator.com/item?id=...)
  if (directHnId !== null) {
    const loaded = await loadHNItemById(directHnId, env, ctx);
    if (loaded.upstreamError) {
      return Response.json(
        { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News API temporarily unavailable" },
        { status: 502 }
      );
    }
    const payload: HNDiscussionLookupResponse = {
      found: loaded.found,
      story: loaded.story,
      comments: loaded.comments,
      cached: loaded.cached,
    };
    return Response.json(payload, {
      status: 200,
      headers: {
        "X-ReaderPod-Cache": loaded.cached ? "HIT" : "MISS",
      },
    });
  }

  // Path 2: Reverse URL lookup via Algolia
  if (!rawUrl) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "A valid url or hn_id query parameter is required" },
      { status: 400 }
    );
  }

  const canonical = canonicalizeLookupUrl(rawUrl);
  if (!canonical) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "Invalid HTTP(S) url parameter" },
      { status: 400 }
    );
  }

  const urlHash = await sha256Hex(canonical.cacheKey);
  const uCacheKey = urlCacheKey(urlHash);
  const cachedUrlEntry = await readR2Json<CachedHNUrlRecord>(env.CONTENT_BUCKET, uCacheKey);

  if (cachedUrlEntry && isCacheFresh(cachedUrlEntry.cached_at, HN_URL_CACHE_TTL_MS)) {
    if (!cachedUrlEntry.found || !cachedUrlEntry.hn_id) {
      const missPayload: HNDiscussionLookupResponse = {
        found: false,
        story: null,
        comments: [],
        cached: true,
      };
      return Response.json(missPayload, {
        status: 200,
        headers: { "X-ReaderPod-Cache": "HIT" },
      });
    }

    const loaded = await loadHNItemById(cachedUrlEntry.hn_id, env, ctx, {
      numComments: cachedUrlEntry.num_comments,
      points: cachedUrlEntry.points,
    });
    if (loaded.upstreamError) {
      return Response.json(
        { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News API temporarily unavailable" },
        { status: 502 }
      );
    }
    const payload: HNDiscussionLookupResponse = {
      found: loaded.found,
      story: loaded.story,
      comments: loaded.comments,
      cached: loaded.cached,
    };
    return Response.json(payload, {
      status: 200,
      headers: { "X-ReaderPod-Cache": loaded.cached ? "HIT" : "MISS" },
    });
  }

  const searchEndpoint =
    `${ALGOLIA_BASE_URL}/search?query=${encodeURIComponent(canonical.canonicalUrl)}` +
    `&tags=story&restrictSearchableAttributes=url&hitsPerPage=20`;
  const searchResult = await fetchAlgoliaJson<AlgoliaSearchResponse>(searchEndpoint);
  if (!searchResult.ok) {
    return Response.json(
      { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News search API temporarily unavailable" },
      { status: 502 }
    );
  }

  const matched = selectBestMatchingAlgoliaHit(rawUrl, searchResult.data.hits);
  if (!matched) {
    const negativeRecord: CachedHNUrlRecord = {
      cached_at: new Date().toISOString(),
      found: false,
      hn_id: null,
    };
    await writeR2Json(env.CONTENT_BUCKET, ctx, uCacheKey, negativeRecord);
    const emptyPayload: HNDiscussionLookupResponse = {
      found: false,
      story: null,
      comments: [],
      cached: false,
    };
    return Response.json(emptyPayload, {
      status: 200,
      headers: { "X-ReaderPod-Cache": "MISS" },
    });
  }

  const positiveRecord: CachedHNUrlRecord = {
    cached_at: new Date().toISOString(),
    found: true,
    hn_id: matched.id,
    num_comments: matched.numComments,
    points: matched.points,
  };
  await writeR2Json(env.CONTENT_BUCKET, ctx, uCacheKey, positiveRecord);

  const loaded = await loadHNItemById(matched.id, env, ctx, {
    numComments: matched.numComments,
    points: matched.points,
  });
  if (loaded.upstreamError) {
    return Response.json(
      { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News API temporarily unavailable" },
      { status: 502 }
    );
  }

  const payload: HNDiscussionLookupResponse = {
    found: loaded.found,
    story: loaded.story,
    comments: loaded.comments,
    cached: loaded.cached,
  };
  return Response.json(payload, {
    status: 200,
    headers: { "X-ReaderPod-Cache": loaded.cached ? "HIT" : "MISS" },
  });
}

export async function handleHNDigest(
  request: Request,
  env: HackerNewsEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  let body: { hn_id?: unknown; target_lang?: unknown; force_refresh?: unknown };
  try {
    body = (await request.json()) as { hn_id?: unknown; target_lang?: unknown; force_refresh?: unknown };
  } catch {
    return Response.json({ code: "INVALID_REQUEST", message: "Invalid JSON request body" }, { status: 400 });
  }

  const hnId =
    typeof body.hn_id === "number" && Number.isSafeInteger(body.hn_id) && body.hn_id > 0
      ? body.hn_id
      : null;
  if (hnId === null) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "hn_id must be a positive integer" },
      { status: 400 }
    );
  }

  const targetLang = sanitizeTargetLang(body.target_lang, "zh-Hans");
  const forceRefresh = body.force_refresh === true;
  const dCacheKey = digestCacheKey(hnId, targetLang);

  if (!forceRefresh) {
    const cachedRecord = await readR2Json<CachedHNDigestRecord>(env.CONTENT_BUCKET, dCacheKey);
    if (cachedRecord && isCacheFresh(cachedRecord.cached_at, HN_DIGEST_CACHE_TTL_MS) && cachedRecord.digest) {
      const responseBody: HNDiscussionDigestDTO = {
        ...cachedRecord.digest,
        cached: true,
      };
      return Response.json(responseBody, {
        status: 200,
        headers: {
          "X-ReaderPod-Cache": "HIT",
          "X-ReaderPod-Cost-MicroUSD": "0",
        },
      });
    }
  }

  const loaded = await loadHNItemById(hnId, env, ctx);
  if (loaded.upstreamError) {
    return Response.json(
      { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News API temporarily unavailable" },
      { status: 502 }
    );
  }
  if (!loaded.found || !loaded.story) {
    return Response.json(
      { code: "HN_STORY_NOT_FOUND", message: "Hacker News discussion not found" },
      { status: 404 }
    );
  }

  const providerModel = normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);

  // Zero comments yet: return an honest empty digest without incurring an AI Gateway call.
  if (loaded.comments.length === 0) {
    const emptyDigest: HNDiscussionDigestDTO = {
      hn_id: hnId,
      target_lang: targetLang,
      overview: loaded.story.title,
      consensus: [],
      debates: [],
      notable_insights: [],
      provider_model: providerModel,
      prompt_version: HN_DIGEST_PROMPT_VERSION,
      cached: false,
      generated_at: new Date().toISOString(),
    };
    return Response.json(emptyDigest, {
      status: 200,
      headers: {
        "X-ReaderPod-Cache": "MISS",
        "X-ReaderPod-Cost-MicroUSD": "0",
      },
    });
  }

  const systemInstruction = buildHNDigestSystemInstruction(targetLang);
  const userPrompt = buildHNDigestUserPrompt({
    title: loaded.story.title,
    url: loaded.story.url,
    points: loaded.story.points,
    numComments: loaded.story.num_comments,
    comments: loaded.comments.map((c) => ({
      id: c.id,
      author: c.author,
      depth: c.depth,
      text: c.text,
    })),
  });

  try {
    const result = await generateText({
      model: createReaderPodLanguageModel(env, {
        action: "hn:digest_structured",
        trigger: "user_tap_summary",
        requestTimeoutMs: AI_TIMEOUT_MS,
      }),
      instructions: systemInstruction,
      prompt: userPrompt,
      temperature: 0.2,
      maxRetries: 0,
      timeout: AI_TIMEOUT_MS,
      providerOptions: HN_AI_PROVIDER_OPTIONS,
      output: Output.object({
        name: "hn_discussion_digest",
        description: "Structured Hacker News debate digest strictly grounded in real comment IDs",
        schema: HNDiscussionDigestOutputSchema,
      }),
    });

    if (result.finishReason !== "stop") {
      return Response.json(
        {
          code: "AI_UPSTREAM_INCOMPLETE",
          message: `HN digest generation ended with finish reason ${result.finishReason || "unknown"}`,
        },
        { status: 502 }
      );
    }

    const grounded = groundHNDigestOutput(result.output, loaded.comments);
    const generatedAt = new Date().toISOString();
    const digestBase: Omit<HNDiscussionDigestDTO, "cached"> = {
      hn_id: hnId,
      target_lang: targetLang,
      overview: grounded.overview,
      consensus: grounded.consensus,
      debates: grounded.debates,
      notable_insights: grounded.notable_insights,
      provider_model: providerModel,
      prompt_version: HN_DIGEST_PROMPT_VERSION,
      generated_at: generatedAt,
    };

    const record: CachedHNDigestRecord = {
      cached_at: generatedAt,
      digest: digestBase,
    };
    await writeR2Json(env.CONTENT_BUCKET, ctx, dCacheKey, record);

    const responseBody: HNDiscussionDigestDTO = {
      ...digestBase,
      cached: false,
    };
    return Response.json(responseBody, {
      status: 200,
      headers: { "X-ReaderPod-Cache": "MISS" },
    });
  } catch (err) {
    return Response.json(
      {
        code: "AI_UPSTREAM_ERROR",
        message: err instanceof Error ? err.message : "Failed to generate Hacker News digest",
      },
      { status: 502 }
    );
  }
}

export async function handleHNTranslateComments(
  request: Request,
  env: HackerNewsEnv,
  ctx?: Pick<ExecutionContext, "waitUntil">
): Promise<Response> {
  let body: { hn_id?: unknown; comment_ids?: unknown; target_lang?: unknown };
  try {
    body = (await request.json()) as { hn_id?: unknown; comment_ids?: unknown; target_lang?: unknown };
  } catch {
    return Response.json({ code: "INVALID_REQUEST", message: "Invalid JSON request body" }, { status: 400 });
  }

  const hnId =
    typeof body.hn_id === "number" && Number.isSafeInteger(body.hn_id) && body.hn_id > 0
      ? body.hn_id
      : null;
  if (hnId === null) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "hn_id must be a positive integer" },
      { status: 400 }
    );
  }

  if (typeof body.target_lang !== "string" || !body.target_lang.trim()) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "target_lang is required" },
      { status: 400 }
    );
  }
  const targetLang = sanitizeTargetLang(body.target_lang, "");
  if (!targetLang) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "Invalid target_lang tag" },
      { status: 400 }
    );
  }

  if (!Array.isArray(body.comment_ids) || body.comment_ids.length === 0) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "comment_ids must be a non-empty array of positive integers" },
      { status: 400 }
    );
  }

  const requestedIds: number[] = [];
  const seenReqIds = new Set<number>();
  for (const rawId of body.comment_ids) {
    if (
      typeof rawId === "number" &&
      Number.isSafeInteger(rawId) &&
      rawId > 0 &&
      !seenReqIds.has(rawId)
    ) {
      seenReqIds.add(rawId);
      requestedIds.push(rawId);
      if (requestedIds.length >= HN_MAX_TRANSLATE_BATCH) break;
    }
  }
  if (requestedIds.length === 0) {
    return Response.json(
      { code: "INVALID_REQUEST", message: "comment_ids must contain at least one positive integer" },
      { status: 400 }
    );
  }

  const tCacheKey = translationsCacheKey(hnId, targetLang);
  const existingCache = await readR2Json<CachedHNTranslationsRecord>(env.CONTENT_BUCKET, tCacheKey);
  const validCachedMap: Record<string, string> =
    existingCache &&
    existingCache.prompt_version === HN_COMMENT_TRANSLATION_PROMPT_VERSION &&
    isCacheFresh(existingCache.updated_at, HN_TRANSLATION_CACHE_TTL_MS) &&
    existingCache.translations
      ? { ...existingCache.translations }
      : {};

  const responseTranslations: Record<string, string> = {};
  const missingIds: number[] = [];
  let cachedCount = 0;

  for (const id of requestedIds) {
    const key = String(id);
    const cachedText = validCachedMap[key];
    if (typeof cachedText === "string" && cachedText.trim().length > 0) {
      responseTranslations[key] = cachedText;
      cachedCount += 1;
    } else {
      missingIds.push(id);
    }
  }

  // Complete cache hit: zero LLM calls, zero cost!
  if (missingIds.length === 0) {
    const payload: HNCommentTranslationResponse = {
      hn_id: hnId,
      target_lang: targetLang,
      translations: responseTranslations,
      cached_count: cachedCount,
      translated_count: 0,
    };
    return Response.json(payload, {
      status: 200,
      headers: {
        "X-ReaderPod-Cache": "HIT",
        "X-ReaderPod-Cost-MicroUSD": "0",
      },
    });
  }

  // Load authoritative HN comments for missing IDs.
  const loaded = await loadHNItemById(hnId, env, ctx);
  if (loaded.upstreamError) {
    return Response.json(
      { code: "HN_UPSTREAM_UNAVAILABLE", message: "Hacker News API temporarily unavailable" },
      { status: 502 }
    );
  }
  if (!loaded.found || !loaded.story) {
    return Response.json(
      { code: "HN_STORY_NOT_FOUND", message: "Hacker News discussion not found" },
      { status: 404 }
    );
  }

  const commentById = new Map<number, HNCommentDTO>(loaded.comments.map((c) => [c.id, c]));
  const toTranslate = missingIds
    .map((id) => commentById.get(id))
    .filter((comment): comment is HNCommentDTO => comment !== undefined);

  if (toTranslate.length === 0) {
    const payload: HNCommentTranslationResponse = {
      hn_id: hnId,
      target_lang: targetLang,
      translations: responseTranslations,
      cached_count: cachedCount,
      translated_count: 0,
    };
    return Response.json(payload, {
      status: 200,
      headers: {
        "X-ReaderPod-Cache": cachedCount > 0 ? "HIT" : "MISS",
        "X-ReaderPod-Cost-MicroUSD": "0",
      },
    });
  }

  const providerModel = normalizeAIGatewayModelId(env.AI_GATEWAY_MODEL);
  const systemInstruction = buildHNCommentTranslationSystemInstruction(targetLang, loaded.story.title);
  const userPrompt = buildHNCommentTranslationUserPrompt(
    toTranslate.map((c) => ({ comment_id: c.id, text: c.text }))
  );

  try {
    const result = await generateText({
      model: createReaderPodLanguageModel(env, {
        action: "hn:translate_comments_structured",
        trigger: "user_tap_translate",
        omitLogPayload: true,
        requestTimeoutMs: AI_TIMEOUT_MS,
      }),
      instructions: systemInstruction,
      prompt: userPrompt,
      temperature: 0.1,
      maxRetries: 0,
      timeout: AI_TIMEOUT_MS,
      providerOptions: HN_AI_PROVIDER_OPTIONS,
      output: Output.array({
        name: "hn_comment_translations",
        description: "Faithful translations for every requested Hacker News comment, keyed by exact numeric comment_id",
        element: HNCommentTranslationItemSchema,
        minItems: 1,
        maxItems: toTranslate.length,
      }),
    });

    if (result.finishReason !== "stop") {
      return Response.json(
        {
          code: "AI_UPSTREAM_INCOMPLETE",
          message: `HN comment translation ended with finish reason ${result.finishReason || "unknown"}`,
        },
        { status: 502 }
      );
    }

    const expectedById = new Map<number, HNCommentDTO>(toTranslate.map((c) => [c.id, c]));
    let newlyTranslatedCount = 0;

    for (const item of result.output) {
      const original = expectedById.get(item.comment_id);
      if (!original) continue;
      const rawTranslated = item.translated_text.trim();
      if (!rawTranslated) continue;
      const resolvedText =
        rawTranslated === NO_TRANSLATION_NEEDED_SENTINEL ? original.text : rawTranslated;
      const key = String(original.id);
      if (!(key in responseTranslations)) {
        newlyTranslatedCount += 1;
      }
      responseTranslations[key] = resolvedText;
      validCachedMap[key] = resolvedText;
    }

    if (newlyTranslatedCount > 0) {
      const updatedCache: CachedHNTranslationsRecord = {
        hn_id: hnId,
        target_lang: targetLang,
        prompt_version: HN_COMMENT_TRANSLATION_PROMPT_VERSION,
        updated_at: new Date().toISOString(),
        translations: validCachedMap,
      };
      await writeR2Json(env.CONTENT_BUCKET, ctx, tCacheKey, updatedCache);
    }

    const payload: HNCommentTranslationResponse = {
      hn_id: hnId,
      target_lang: targetLang,
      translations: responseTranslations,
      cached_count: cachedCount,
      translated_count: newlyTranslatedCount,
      provider_model: providerModel,
    };
    return Response.json(payload, {
      status: 200,
      headers: {
        "X-ReaderPod-Cache": cachedCount > 0 ? "PARTIAL" : "MISS",
      },
    });
  } catch (err) {
    return Response.json(
      {
        code: "AI_UPSTREAM_ERROR",
        message: err instanceof Error ? err.message : "Failed to translate Hacker News comments",
      },
      { status: 502 }
    );
  }
}
