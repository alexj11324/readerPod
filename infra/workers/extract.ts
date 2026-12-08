import { Readability } from "@mozilla/readability";
import { parseHTML } from "linkedom/worker";
import { capturePostHogEvent, type PostHogEnv } from "./authors";
import {
  formatMarkdownToContentBlocks,
  runApifyWebsiteCrawler,
  type ApifyEnv,
} from "./apify";

export type ExtractorProvider =
  | "dom_readability"
  | "exa_contents"
  | "firecrawl"
  | "apify_crawler";

export interface ExtractEnv extends PostHogEnv, ApifyEnv {
  EXA_API_KEY?: string;
  FIRECRAWL_API_KEY?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
}

export const EXTRACTION_BLOCKLIST_DOMAINS: readonly string[] = [
  "washingtonpost.com",
  "wsj.com",
];

function extractNormalizedHostname(domainOrUrl: string): string {
  const trimmed = domainOrUrl.trim().toLowerCase();
  if (!trimmed) return "";
  try {
    const parsed = trimmed.includes("://") ? new URL(trimmed) : new URL(`https://${trimmed}`);
    return parsed.hostname.toLowerCase().replace(/\.+$/, "");
  } catch {
    return trimmed.replace(/^https?:\/\//, "").split(/[/?#]/)[0].replace(/\.+$/, "");
  }
}

export function getEffectiveBlocklistDomains(extraCsv?: string): string[] {
  const domains = new Set<string>(EXTRACTION_BLOCKLIST_DOMAINS);
  if (extraCsv) {
    for (const part of extraCsv.split(",")) {
      const normalized = extractNormalizedHostname(part).replace(/^www\./, "");
      if (normalized) {
        domains.add(normalized);
      }
    }
  }
  return Array.from(domains);
}

/**
 * Matches apex domain AND any subdomain (e.g. `wsj.com`, `www.wsj.com`, `cn.wsj.com`).
 * Accepts either a bare hostname or a full URL.
 */
export function isBlocklistedDomain(domainOrUrl: string, extraCsv?: string): boolean {
  const host = extractNormalizedHostname(domainOrUrl);
  if (!host) return false;
  for (const blocked of getEffectiveBlocklistDomains(extraCsv)) {
    if (host === blocked || host.endsWith(`.${blocked}`)) {
      return true;
    }
  }
  return false;
}

export interface ExtractedBlock {
  locator_id: string;
  position: number;
  block_type:
    | "cover"
    | "heading"
    | "paragraph"
    | "blockquote"
    | "list_item"
    | "code"
    | "image"
    | "divider";
  level: number | null;
  plain_text: string;
  media_ref: string | null;
}

export interface WebExtractResponse {
  title: string;
  authors: string[];
  author_avatar_url: string | null;
  summary: string;
  hero_image_url: string | null;
  published_at: string | null;
  estimated_reading_minutes: number;
  blocks: ExtractedBlock[];
  extractor_provider?: ExtractorProvider;
  skipped_providers?: string[];
}

interface RawBlock {
  block_type: ExtractedBlock["block_type"];
  level: number | null;
  plain_text: string;
  media_ref: string | null;
}

interface JsonLdMetadata {
  authorNames: string[];
  authorAvatarUrl: string | null;
  publisherName: string | null;
  publishedAt: string | null;
}

const DESKTOP_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
const MOBILE_USER_AGENT =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

const FETCH_TIMEOUT_MS = 10_000;
const MAX_HTML_BYTES = 4 * 1024 * 1024; // 4 MB safety cap

const NOISE_CONTAINER_SELECTOR = [
  "script",
  "style",
  "noscript",
  "template",
  "svg",
  "canvas",
  "form",
  "button",
  "input",
  "select",
  "textarea",
  "nav",
  "footer",
  "aside",
  "[role='navigation']",
  "[role='banner']",
  "[role='contentinfo']",
  "[role='complementary']",
  "[aria-hidden='true']",
  "#js_tags",
  "#js_profile_qrcode",
  ".qr_code_pc",
  ".qr_code_pc_outer",
  ".rich_media_tool",
  ".reward_area",
  ".original_area_primary",
  ".js_underline_content",
].join(",");

const NOISE_CLASS_ID_RE =
  /(?:^|[\s_-])(author[-_]?bio|author[-_]?card|author[-_]?box|author[-_]?info|writer[-_]?bio|about[-_]?author|byline[-_]?card|qrcode|qr[-_]?code|share[-_]?(?:bar|box|buttons?|links?)|social[-_]?(?:share|links?|bar)|related[-_]?(?:posts?|articles?|stories|links?)|recommended[-_]?(?:posts?|articles?)|more[-_]?stories|read[-_]?next|newsletter[-_]?(?:signup|box|form|cta)|subscribe[-_]?(?:box|form|banner|cta)|comments?[-_]?(?:section|list|area)|footer[-_]?widget|sidebar|promo[-_]?box|ad[-_]?slot|advertisement)(?:$|[\s_-])/i;

const HERO_CONTAINER_RE =
  /(?:^|[\s_-])(hero|cover|featured|lead[-_]?image|post[-_]?image|article[-_]?image|banner|masthead|entry[-_]?thumbnail|article[-_]?hero)(?:$|[\s_-])/i;

const NOISE_IMAGE_ATTR_RE =
  /(作者头像|头像|二维码|avatar|head[-_]?img|profile[-_]?pic|author[-_]?photo|author[-_]?img|qrcode|qr[-_]?code|emoji|emoticon|favicon|site[-_]?logo|brand[-_]?logo|badge|spacer|pixel|tracking|1x1|blank\.gif)/i;

const NOISE_IMAGE_URL_RE =
  /(\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|wx_fmt=svg|\/avatar\/|\/avatars\/|gravatar\.com\/avatar|qrcode|qr_code|\/emoji\/|\/emojis\/|pixel\.gif|spacer\.gif|blank\.gif|1x1\.|doubleclick\.net|google-analytics\.com|facebook\.com\/tr)/i;

const NOISE_PARAGRAPH_PATTERNS: RegExp[] = [
  /^(share|tweet|pin|email|print|copy link|subscribe|sign up|log in|sign in|read more|continue reading)\.?$/i,
  /^(follow us on|join our newsletter|subscribe to our newsletter)/i,
  /^(长按识别二维码|扫码关注|点击上方|点击蓝字|阅读原文|往期推荐|往期回顾|更多精彩|点赞|在看|转发|分享收藏)/,
  /^(作者简介|关于作者|本文来源|责任编辑|编辑：|校对：|审核：|排版：|题图来源|图片来源：网络)/,
];

const CJK_CHAR_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/;
const CJK_GLOBAL_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/g;

function isPrivateOrBlockedHost(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host === "::1" ||
    host === "0.0.0.0" ||
    host.endsWith(".local") ||
    host.endsWith(".internal")
  ) {
    return true;
  }
  const ipv4Match = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (ipv4Match) {
    const a = Number(ipv4Match[1]);
    const b = Number(ipv4Match[2]);
    if (
      a === 10 ||
      a === 127 ||
      a === 0 ||
      (a === 169 && b === 254) ||
      (a === 192 && b === 168) ||
      (a === 172 && b >= 16 && b <= 31)
    ) {
      return true;
    }
  }
  return false;
}

function resolveHttpUrl(raw: string | null | undefined, baseUrl: string): string | null {
  if (!raw) return null;
  let cleaned = raw.trim().replace(/\\\//g, "/");
  if (!cleaned || cleaned.startsWith("data:") || cleaned.startsWith("blob:") || cleaned.startsWith("javascript:")) {
    return null;
  }
  if (cleaned.startsWith("//")) {
    cleaned = `https:${cleaned}`;
  }
  try {
    const parsed = new URL(cleaned, baseUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return null;
    }
    if (
      parsed.protocol === "http:" &&
      (parsed.hostname.includes("qpic.cn") ||
        parsed.hostname.includes("qlogo.cn") ||
        parsed.hostname.includes("weixin.qq.com"))
    ) {
      parsed.protocol = "https:";
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

function normalizedImageDedupKey(urlString: string): string {
  try {
    const u = new URL(urlString);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    const path = u.pathname.replace(/\/+$/, "");
    return `${host}${path}`;
  } catch {
    return urlString.trim().toLowerCase();
  }
}

function cleanTextWhitespace(raw: string): string {
  // Collapse standard whitespace while preserving CJK tightness
  let text = raw
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200d\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
  // Remove accidental single spaces inserted between two CJK characters/punctuation
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  // Run twice for adjacent pairs like "中 文 字"
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  return text.trim();
}

function decodeHtmlEntitiesMinimal(raw: string): string {
  return raw
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, " ");
}

function cleanFallbackTitle(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    const parts = u.pathname
      .split("/")
      .map((p) => {
        try {
          return decodeURIComponent(p);
        } catch {
          return p;
        }
      })
      .filter((p) => p.length > 0);
    if (parts.length === 0) return host || "Article";
    const last = parts[parts.length - 1].replace(/\.(html?|php|aspx?|jsp)$/i, "");
    const lower = last.toLowerCase();
    if (!last || lower === "index" || lower === "default" || lower === "home") {
      return host || "Article";
    }
    const spaced = last.replace(/[-_]+/g, " ").replace(/\s+/g, " ").trim();
    if (!spaced) return host || "Article";
    return spaced.charAt(0).toUpperCase() + spaced.slice(1);
  } catch {
    return "Article";
  }
}

function getMetaContent(doc: Document, keys: string[]): string | null {
  const metas = Array.from(doc.querySelectorAll("meta"));
  for (const key of keys) {
    const lower = key.toLowerCase();
    for (const meta of metas) {
      const prop = (meta.getAttribute("property") || "").toLowerCase();
      const name = (meta.getAttribute("name") || "").toLowerCase();
      const itemProp = (meta.getAttribute("itemprop") || "").toLowerCase();
      if (prop === lower || name === lower || itemProp === lower) {
        const content = (meta.getAttribute("content") || "").trim();
        if (content) return cleanTextWhitespace(decodeHtmlEntitiesMinimal(content));
      }
    }
  }
  return null;
}

function parseIsoDate(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  // Unix timestamp in seconds (10 digits)
  if (/^\d{10}$/.test(trimmed)) {
    const ms = Number(trimmed) * 1000;
    const d = new Date(ms);
    if (!Number.isNaN(d.getTime())) return d.toISOString();
  }
  const d = new Date(trimmed);
  if (!Number.isNaN(d.getTime()) && d.getUTCFullYear() >= 1990 && d.getUTCFullYear() <= 2100) {
    return d.toISOString();
  }
  return null;
}

function extractJsonLdMetadata(doc: Document, baseUrl: string): JsonLdMetadata {
  const result: JsonLdMetadata = {
    authorNames: [],
    authorAvatarUrl: null,
    publisherName: null,
    publishedAt: null,
  };
  const scripts = Array.from(doc.querySelectorAll('script[type="application/ld+json"]'));
  const seenAuthors = new Set<string>();

  const visitAuthor = (authorNode: unknown): void => {
    if (!authorNode) return;
    if (typeof authorNode === "string") {
      const cleaned = cleanTextWhitespace(authorNode);
      if (cleaned && !seenAuthors.has(cleaned.toLowerCase())) {
        seenAuthors.add(cleaned.toLowerCase());
        result.authorNames.push(cleaned);
      }
      return;
    }
    if (Array.isArray(authorNode)) {
      for (const item of authorNode) visitAuthor(item);
      return;
    }
    if (typeof authorNode === "object") {
      const obj = authorNode as Record<string, unknown>;
      if (typeof obj.name === "string") {
        visitAuthor(obj.name);
      }
      if (!result.authorAvatarUrl) {
        const img = obj.image ?? obj.logo;
        if (typeof img === "string") {
          result.authorAvatarUrl = resolveHttpUrl(img, baseUrl);
        } else if (img && typeof img === "object" && typeof (img as Record<string, unknown>).url === "string") {
          result.authorAvatarUrl = resolveHttpUrl((img as Record<string, unknown>).url as string, baseUrl);
        }
      }
    }
  };

  const visitNode = (node: unknown): void => {
    if (!node) return;
    if (Array.isArray(node)) {
      for (const item of node) visitNode(item);
      return;
    }
    if (typeof node !== "object") return;
    const obj = node as Record<string, unknown>;
    if (Array.isArray(obj["@graph"])) {
      visitNode(obj["@graph"]);
    }
    if (obj.author) {
      visitAuthor(obj.author);
    }
    if (!result.publisherName && obj.publisher && typeof obj.publisher === "object") {
      const pub = obj.publisher as Record<string, unknown>;
      if (typeof pub.name === "string") {
        const cleaned = cleanTextWhitespace(pub.name);
        if (cleaned) result.publisherName = cleaned;
      }
    }
    if (!result.publishedAt) {
      const dateCandidate =
        (typeof obj.datePublished === "string" && obj.datePublished) ||
        (typeof obj.dateCreated === "string" && obj.dateCreated) ||
        null;
      if (dateCandidate) {
        result.publishedAt = parseIsoDate(dateCandidate);
      }
    }
  };

  for (const script of scripts) {
    const raw = (script.textContent || "").trim();
    if (!raw) continue;
    try {
      const parsed = JSON.parse(raw) as unknown;
      visitNode(parsed);
    } catch {
      // Ignore malformed JSON-LD blocks
    }
  }
  return result;
}

function extractWeChatMetadata(
  rawHtml: string,
  doc: Document,
  baseUrl: string
): {
  nickname: string | null;
  author: string | null;
  avatarUrl: string | null;
  publishedAt: string | null;
  title: string | null;
} {
  let nickname: string | null = null;
  const nickPatterns = [
    /var\s+nickname\s*=\s*htmlDecode\(["']([^"']+)["']\)/,
    /var\s+nickname\s*=\s*["']([^"']+)["']/,
  ];
  for (const re of nickPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const cleaned = cleanTextWhitespace(decodeHtmlEntitiesMinimal(m[1]));
      if (cleaned) {
        nickname = cleaned;
        break;
      }
    }
  }
  if (!nickname) {
    const jsName = doc.querySelector("#js_name");
    if (jsName?.textContent) {
      const cleaned = cleanTextWhitespace(jsName.textContent);
      if (cleaned) nickname = cleaned;
    }
  }

  let author: string | null = null;
  const authorPatterns = [
    /var\s+author\s*=\s*htmlDecode\(["']([^"']+)["']\)/,
    /var\s+author\s*=\s*["']([^"']+)["']/,
  ];
  for (const re of authorPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const cleaned = cleanTextWhitespace(decodeHtmlEntitiesMinimal(m[1]));
      if (cleaned) {
        author = cleaned;
        break;
      }
    }
  }
  if (!author) {
    const jsAuthor = doc.querySelector("#js_author_name");
    if (jsAuthor?.textContent) {
      const cleaned = cleanTextWhitespace(jsAuthor.textContent);
      if (cleaned) author = cleaned;
    }
  }

  let avatarUrl: string | null = null;
  const avatarPatterns = [
    /ori_head_img_url\s*=\s*["'](https?:[^"']+)["']/,
    /round_head_img\s*=\s*["'](https?:[^"']+)["']/,
    /hd_head_img\s*=\s*["'](https?:[^"']+)["']/,
  ];
  for (const re of avatarPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const resolved = resolveHttpUrl(m[1], baseUrl);
      if (resolved) {
        avatarUrl = resolved;
        break;
      }
    }
  }

  let publishedAt: string | null = null;
  const ctMatch = rawHtml.match(/var\s+ct\s*=\s*["']?(\d{10})["']?/);
  if (ctMatch?.[1]) {
    publishedAt = parseIsoDate(ctMatch[1]);
  }

  let title: string | null = null;
  const titleEl = doc.querySelector("#activity-name");
  if (titleEl?.textContent) {
    const cleaned = cleanTextWhitespace(titleEl.textContent);
    if (cleaned) title = cleaned;
  }

  return { nickname, author, avatarUrl, publishedAt, title };
}

function resolveImgElementSrc(img: Element, baseUrl: string): string | null {
  const candidates = [
    img.getAttribute("data-src"),
    img.getAttribute("data-original"),
    img.getAttribute("data-lazy-src"),
    img.getAttribute("data-actualsrc"),
    img.getAttribute("data-url"),
    img.getAttribute("src"),
  ];
  for (const candidate of candidates) {
    const resolved = resolveHttpUrl(candidate, baseUrl);
    if (resolved) return resolved;
  }
  const srcset = img.getAttribute("data-srcset") || img.getAttribute("srcset");
  if (srcset) {
    const entries = srcset
      .split(",")
      .map((part) => part.trim().split(/\s+/)[0])
      .filter(Boolean);
    // Prefer the last (typically highest-res) valid candidate
    for (let i = entries.length - 1; i >= 0; i--) {
      const resolved = resolveHttpUrl(entries[i], baseUrl);
      if (resolved) return resolved;
    }
  }
  return null;
}

function isNoiseImage(img: Element, resolvedUrl: string): boolean {
  if (NOISE_IMAGE_URL_RE.test(resolvedUrl)) return true;

  const alt = img.getAttribute("alt") || "";
  const cls = img.getAttribute("class") || "";
  const id = img.getAttribute("id") || "";
  const title = img.getAttribute("title") || "";
  const combined = `${alt} ${cls} ${id} ${title}`;
  if (NOISE_IMAGE_ATTR_RE.test(combined)) return true;

  const wAttr = img.getAttribute("width") || img.getAttribute("data-w");
  const hAttr = img.getAttribute("height") || img.getAttribute("data-h");
  const w = wAttr ? Number.parseInt(wAttr, 10) : Number.NaN;
  const h = hAttr ? Number.parseInt(hAttr, 10) : Number.NaN;
  if ((!Number.isNaN(w) && w > 0 && w < 48) || (!Number.isNaN(h) && h > 0 && h < 48)) {
    return true;
  }

  return false;
}

function hasExplicitHeroImageInDom(doc: Document, heroKey: string, baseUrl: string): boolean {
  const containers = Array.from(doc.querySelectorAll("header, figure, div, section"));
  for (const el of containers) {
    const tag = el.tagName.toLowerCase();
    const classAndId = `${el.getAttribute("class") || ""} ${el.getAttribute("id") || ""}`;
    if (tag !== "header" && !HERO_CONTAINER_RE.test(classAndId)) {
      continue;
    }
    const imgs = Array.from(el.querySelectorAll("img"));
    for (const img of imgs) {
      const src = resolveImgElementSrc(img, baseUrl);
      if (src && normalizedImageDedupKey(src) === heroKey) {
        return true;
      }
    }
  }
  return false;
}

function normalizeLazyImagesAndStripNoise(root: Document | Element, baseUrl: string): void {
  // 1. Promote lazy image attributes to `src` before Readability inspects them
  const imgs = Array.from(root.querySelectorAll("img"));
  for (const img of imgs) {
    const resolved = resolveImgElementSrc(img, baseUrl);
    if (!resolved || isNoiseImage(img, resolved)) {
      img.remove();
      continue;
    }
    img.setAttribute("src", resolved);
  }

  // 2. Remove obvious non-article containers
  for (const el of Array.from(root.querySelectorAll(NOISE_CONTAINER_SELECTOR))) {
    el.remove();
  }

  // 3. Remove author-bio, qrcode, related-posts, and share widgets by class/id
  const candidates = Array.from(root.querySelectorAll("div, section, aside, ul, ol, p, figure"));
  for (const el of candidates) {
    const classAndId = `${el.getAttribute("class") || ""} ${el.getAttribute("id") || ""}`.trim();
    if (!classAndId) continue;
    if (NOISE_CLASS_ID_RE.test(classAndId)) {
      // Never accidentally delete the main article body container itself
      const textLen = (el.textContent || "").trim().length;
      if (textLen < 1200 && el.id !== "js_content") {
        el.remove();
      }
    }
  }
}

function isNoiseParagraph(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed) return true;
  if (trimmed.length <= 2 && !CJK_CHAR_RE.test(trimmed)) return true;
  for (const re of NOISE_PARAGRAPH_PATTERNS) {
    if (re.test(trimmed)) return true;
  }
  return false;
}

function appendTextSegment(buffer: string, piece: string): string {
  if (!piece) return buffer;
  if (!buffer) return piece;
  const lastChar = buffer[buffer.length - 1];
  const firstChar = piece[0];
  // Never insert artificial space between adjacent CJK characters (e.g. WeChat <span> splits)
  if (CJK_CHAR_RE.test(lastChar) && CJK_CHAR_RE.test(firstChar)) {
    return buffer + piece;
  }
  if (/\s/.test(lastChar) || /\s/.test(firstChar)) {
    return buffer + piece;
  }
  // Keep tight punctuation attachment
  if (/[.,;:!?)\]】」』”’、。，；：！？]/.test(firstChar)) {
    return buffer + piece;
  }
  if (/[(\[【「『“‘]/.test(lastChar)) {
    return buffer + piece;
  }
  return `${buffer} ${piece}`;
}

function collectInlineText(node: Node): string {
  if (node.nodeType === 3) {
    return node.nodeValue || "";
  }
  if (node.nodeType !== 1) return "";
  const el = node as Element;
  const tag = el.tagName.toLowerCase();
  if (tag === "br") return "\n";
  if (tag === "img" || tag === "svg" || tag === "script" || tag === "style") return "";

  let acc = "";
  for (const child of Array.from(el.childNodes)) {
    const part = collectInlineText(child);
    if (!part) continue;
    if (part === "\n") {
      acc += "\n";
    } else {
      acc = appendTextSegment(acc, part);
    }
  }
  return acc;
}

function walkDomToBlocks(root: Element, baseUrl: string): RawBlock[] {
  const blocks: RawBlock[] = [];
  const seenImageKeys = new Set<string>();

  const emitTextParagraphs = (rawText: string, blockType: "paragraph" | "blockquote" | "list_item"): void => {
    // Split on double newlines (from <br><br> in classic HTML essays)
    const chunks = rawText.split(/\n{2,}/);
    for (const chunk of chunks) {
      const cleaned = cleanTextWhitespace(chunk.replace(/\n+/g, " "));
      if (!cleaned || isNoiseParagraph(cleaned)) continue;
      blocks.push({
        block_type: blockType,
        level: null,
        plain_text: cleaned,
        media_ref: null,
      });
    }
  };

  const emitImage = (img: Element, caption: string = ""): void => {
    const resolved = resolveImgElementSrc(img, baseUrl);
    if (!resolved || isNoiseImage(img, resolved)) return;
    const key = normalizedImageDedupKey(resolved);
    if (seenImageKeys.has(key)) return;
    seenImageKeys.add(key);
    const cleanedCaption = cleanTextWhitespace(caption || img.getAttribute("alt") || "");
    const safeCaption =
      cleanedCaption && !NOISE_IMAGE_ATTR_RE.test(cleanedCaption) && cleanedCaption.length <= 240
        ? cleanedCaption
        : "";
    blocks.push({
      block_type: "image",
      level: null,
      plain_text: safeCaption,
      media_ref: resolved,
    });
  };

  const BLOCK_TAGS = new Set([
    "p",
    "div",
    "section",
    "article",
    "main",
    "blockquote",
    "pre",
    "ul",
    "ol",
    "li",
    "figure",
    "table",
    "tr",
    "td",
    "th",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "hr",
    "dl",
    "dt",
    "dd",
  ]);

  const hasBlockDescendants = (el: Element): boolean => {
    for (const child of Array.from(el.children)) {
      const t = child.tagName.toLowerCase();
      if (BLOCK_TAGS.has(t)) return true;
      if (hasBlockDescendants(child)) return true;
    }
    return false;
  };

  const walkMixedInlineContainer = (el: Element, textType: "paragraph" | "blockquote" | "list_item"): void => {
    let textBuf = "";
    const flush = (): void => {
      if (textBuf.trim()) {
        emitTextParagraphs(textBuf, textType);
      }
      textBuf = "";
    };

    const visitInline = (node: Node): void => {
      if (node.nodeType === 3) {
        const v = node.nodeValue || "";
        if (v) textBuf = appendTextSegment(textBuf, v);
        return;
      }
      if (node.nodeType !== 1) return;
      const childEl = node as Element;
      const tag = childEl.tagName.toLowerCase();
      if (tag === "br") {
        textBuf += "\n";
        return;
      }
      if (tag === "img") {
        flush();
        emitImage(childEl);
        return;
      }
      if (tag === "hr") {
        flush();
        blocks.push({ block_type: "divider", level: null, plain_text: "", media_ref: null });
        return;
      }
      if (tag === "svg" || tag === "script" || tag === "style") return;
      for (const grandChild of Array.from(childEl.childNodes)) {
        visitInline(grandChild);
      }
    };

    for (const child of Array.from(el.childNodes)) {
      visitInline(child);
    }
    flush();
  };

  const walkNode = (node: Node): void => {
    if (node.nodeType === 3) {
      const txt = cleanTextWhitespace(node.nodeValue || "");
      if (txt && txt.length >= 2 && !isNoiseParagraph(txt)) {
        blocks.push({
          block_type: "paragraph",
          level: null,
          plain_text: txt,
          media_ref: null,
        });
      }
      return;
    }
    if (node.nodeType !== 1) return;
    const el = node as Element;
    const tag = el.tagName.toLowerCase();

    if (tag === "script" || tag === "style" || tag === "noscript" || tag === "svg") {
      return;
    }

    // Headings
    if (/^h[1-6]$/.test(tag)) {
      const level = Number.parseInt(tag[1], 10);
      const text = cleanTextWhitespace(collectInlineText(el).replace(/\n+/g, " "));
      if (text && !isNoiseParagraph(text)) {
        blocks.push({
          block_type: "heading",
          level,
          plain_text: text,
          media_ref: null,
        });
      }
      return;
    }

    // Horizontal rule -> divider
    if (tag === "hr") {
      if (blocks.length > 0 && blocks[blocks.length - 1].block_type !== "divider") {
        blocks.push({
          block_type: "divider",
          level: null,
          plain_text: "",
          media_ref: null,
        });
      }
      return;
    }

    // Code block
    if (tag === "pre") {
      const codeEl = el.querySelector("code") || el;
      const codeText = (codeEl.textContent || "").replace(/\r\n/g, "\n").trim();
      if (codeText) {
        blocks.push({
          block_type: "code",
          level: null,
          plain_text: codeText,
          media_ref: null,
        });
      }
      return;
    }

    // Image
    if (tag === "img") {
      emitImage(el);
      return;
    }

    // Figure (image + optional figcaption)
    if (tag === "figure") {
      const imgs = Array.from(el.querySelectorAll("img"));
      const figcaption = el.querySelector("figcaption");
      const caption = figcaption ? cleanTextWhitespace(collectInlineText(figcaption)) : "";
      if (imgs.length > 0) {
        imgs.forEach((img, idx) => emitImage(img, idx === imgs.length - 1 ? caption : ""));
        return;
      }
      // Fall through for non-image figures (e.g. code/table figures)
      for (const child of Array.from(el.childNodes)) {
        walkNode(child);
      }
      return;
    }

    // Blockquote
    if (tag === "blockquote") {
      if (!hasBlockDescendants(el)) {
        walkMixedInlineContainer(el, "blockquote");
        return;
      }
      // Collect nested paragraphs as blockquote blocks, preserving any images
      const beforeCount = blocks.length;
      for (const child of Array.from(el.childNodes)) {
        walkNode(child);
      }
      for (let i = beforeCount; i < blocks.length; i++) {
        if (blocks[i].block_type === "paragraph") {
          blocks[i].block_type = "blockquote";
        }
      }
      return;
    }

    // Lists
    if (tag === "ul" || tag === "ol") {
      for (const child of Array.from(el.children)) {
        if (child.tagName.toLowerCase() === "li") {
          if (!hasBlockDescendants(child)) {
            walkMixedInlineContainer(child, "list_item");
          } else {
            const beforeCount = blocks.length;
            for (const grandChild of Array.from(child.childNodes)) {
              walkNode(grandChild);
            }
            for (let i = beforeCount; i < blocks.length; i++) {
              if (blocks[i].block_type === "paragraph") {
                blocks[i].block_type = "list_item";
              }
            }
          }
        }
      }
      return;
    }

    // Paragraphs & leaf block containers
    if (tag === "p" || !hasBlockDescendants(el)) {
      walkMixedInlineContainer(el, "paragraph");
      return;
    }

    // Structural container: walk children in exact document order, grouping adjacent inline runs
    let inlineBuf = "";
    const flushInlineBuf = (): void => {
      if (inlineBuf.trim()) {
        emitTextParagraphs(inlineBuf, "paragraph");
      }
      inlineBuf = "";
    };

    for (const child of Array.from(el.childNodes)) {
      if (child.nodeType === 3) {
        const val = child.nodeValue || "";
        if (val.trim()) {
          inlineBuf = appendTextSegment(inlineBuf, val);
        }
      } else if (child.nodeType === 1) {
        const childTag = (child as Element).tagName.toLowerCase();
        if (childTag === "br") {
          inlineBuf += "\n";
        } else if (BLOCK_TAGS.has(childTag) || childTag === "img") {
          flushInlineBuf();
          walkNode(child);
        } else {
          // Inline element (span, a, strong, em, etc.) that might contain an <img>
          const childEl = child as Element;
          if (childEl.querySelector("img")) {
            flushInlineBuf();
            walkMixedInlineContainer(childEl, "paragraph");
          } else {
            const txt = collectInlineText(childEl);
            if (txt.trim()) {
              inlineBuf = appendTextSegment(inlineBuf, txt);
            }
          }
        }
      }
    }
    flushInlineBuf();
  };

  for (const child of Array.from(root.childNodes)) {
    walkNode(child);
  }

  return blocks;
}

async function computeBlockLocator(position: number, plainText: string): Promise<string> {
  const normalized = plainText.trim().split(/\s+/).filter(Boolean).join(" ");
  const bytes = new TextEncoder().encode(normalized);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  const view = new Uint8Array(digest);
  const hex = Array.from(view.slice(0, 4))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  return `blk_v1_${String(position).padStart(4, "0")}_${hex}`;
}

function estimateReadingMinutes(blocks: RawBlock[]): number {
  let effectiveWords = 0;
  for (const b of blocks) {
    if (b.block_type === "image" || b.block_type === "cover" || b.block_type === "divider") {
      continue;
    }
    const text = b.plain_text;
    const cjkCount = (text.match(CJK_GLOBAL_RE) || []).length;
    const nonCjk = text.replace(CJK_GLOBAL_RE, " ");
    const latinWords = nonCjk.trim().split(/\s+/).filter(Boolean).length;
    effectiveWords += latinWords + Math.ceil(cjkCount / 2);
  }
  return Math.max(1, Math.ceil(effectiveWords / 225));
}

export async function extractArticleFromHtml(rawHtml: string, effectiveUrl: string): Promise<WebExtractResponse> {
  const parsedUrl = new URL(effectiveUrl);
  const cleanHost = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");
  const isWeChat = cleanHost.includes("weixin.qq.com");

  const { document: origDoc } = parseHTML(rawHtml);

  // 1. Metadata extraction from untouched DOM
  const jsonLd = extractJsonLdMetadata(origDoc, effectiveUrl);
  const wechatMeta = isWeChat
    ? extractWeChatMetadata(rawHtml, origDoc, effectiveUrl)
    : { nickname: null, author: null, avatarUrl: null, publishedAt: null, title: null };

  const ogTitle = getMetaContent(origDoc, ["og:title", "twitter:title"]);
  const docTitle = origDoc.title ? cleanTextWhitespace(origDoc.title) : null;
  const h1El = origDoc.querySelector("h1");
  const h1Title = h1El?.textContent ? cleanTextWhitespace(h1El.textContent) : null;

  const metaDescription = getMetaContent(origDoc, ["og:description", "description", "twitter:description"]);
  const rawHero = getMetaContent(origDoc, ["og:image", "og:image:secure_url", "twitter:image"]);
  const heroImageUrl = resolveHttpUrl(rawHero, effectiveUrl);
  const heroKey = heroImageUrl ? normalizedImageDedupKey(heroImageUrl) : null;

  // Check structural hero container BEFORE Readability strips <header>
  const hasExplicitHero = heroKey ? hasExplicitHeroImageInDom(origDoc, heroKey, effectiveUrl) : false;

  // Published date
  const timeEl = origDoc.querySelector("time[datetime]");
  const publishedAt =
    wechatMeta.publishedAt ||
    jsonLd.publishedAt ||
    parseIsoDate(
      getMetaContent(origDoc, [
        "article:published_time",
        "og:article:published_time",
        "pubdate",
        "publishdate",
        "dc.date.issued",
        "date",
      ])
    ) ||
    parseIsoDate(timeEl?.getAttribute("datetime"));

  // 2. Isolate primary article DOM
  let articleRoot: Element | null = null;
  let readabilityTitle: string | null = null;
  let readabilityByline: string | null = null;
  let readabilityExcerpt: string | null = null;

  if (isWeChat) {
    const wechatContent = origDoc.querySelector("#js_content");
    if (wechatContent) {
      normalizeLazyImagesAndStripNoise(wechatContent, effectiveUrl);
      articleRoot = wechatContent;
    }
  }

  if (!articleRoot) {
    // Parse a dedicated copy for Readability (Readability mutates the DOM in place)
    const { document: readDoc } = parseHTML(rawHtml);
    normalizeLazyImagesAndStripNoise(readDoc, effectiveUrl);

    try {
      const reader = new Readability(readDoc, {
        charThreshold: 120,
        keepClasses: false,
      });
      const parsed = reader.parse();
      if (parsed?.content) {
        readabilityTitle = parsed.title ? cleanTextWhitespace(parsed.title) : null;
        readabilityByline = parsed.byline ? cleanTextWhitespace(parsed.byline) : null;
        readabilityExcerpt = parsed.excerpt ? cleanTextWhitespace(parsed.excerpt) : null;
        const { document: contentDoc } = parseHTML(`<!doctype html><html><body>${parsed.content}</body></html>`);
        normalizeLazyImagesAndStripNoise(contentDoc, effectiveUrl);
        articleRoot = contentDoc.body;
      }
    } catch {
      // Fall back to semantic container below
    }

    if (!articleRoot) {
      normalizeLazyImagesAndStripNoise(origDoc, effectiveUrl);
      articleRoot =
        origDoc.querySelector("article") ||
        origDoc.querySelector("main") ||
        origDoc.querySelector('[role="main"]') ||
        origDoc.body;
    }
  }

  // 3. Resolve Title
  const resolvedTitle =
    wechatMeta.title ||
    ogTitle ||
    readabilityTitle ||
    h1Title ||
    docTitle ||
    cleanFallbackTitle(effectiveUrl);

  // 4. Resolve Authors & Avatar
  const rawMetaAuthor = getMetaContent(origDoc, ["author", "article:author", "parsely-author", "dc.creator"]);
  const siteName = getMetaContent(origDoc, ["og:site_name", "application-name"]);
  let authors: string[] = [];

  if (jsonLd.authorNames.length > 0) {
    authors = jsonLd.authorNames;
  } else if (
    rawMetaAuthor &&
    !rawMetaAuthor.toLowerCase().startsWith("http://") &&
    !rawMetaAuthor.toLowerCase().startsWith("https://")
  ) {
    authors = rawMetaAuthor
      .split(",")
      .map((s) => cleanTextWhitespace(s))
      .filter(Boolean);
  } else if (readabilityByline) {
    authors = readabilityByline
      .replace(/^by\s+/i, "")
      .split(",")
      .map((s) => cleanTextWhitespace(s))
      .filter(Boolean);
  } else if (siteName) {
    authors = [siteName];
  } else if (jsonLd.publisherName) {
    authors = [jsonLd.publisherName];
  } else if (cleanHost) {
    authors = [cleanHost];
  }

  if (isWeChat && wechatMeta.nickname) {
    const existingAuthor = wechatMeta.author || authors[0] || "";
    if (
      existingAuthor &&
      existingAuthor.toLowerCase() !== wechatMeta.nickname.toLowerCase() &&
      !existingAuthor.toLowerCase().includes("weixin.qq.com")
    ) {
      authors = [`${wechatMeta.nickname} · ${existingAuthor}`];
    } else {
      authors = [wechatMeta.nickname];
    }
  }

  const authorAvatarUrl = wechatMeta.avatarUrl || jsonLd.authorAvatarUrl || null;

  // 5. Walk cleaned DOM tree in exact document order
  let parsedBlocks: RawBlock[] = articleRoot ? walkDomToBlocks(articleRoot, effectiveUrl) : [];

  // Drop duplicate leading heading matching the article title
  if (
    parsedBlocks.length > 0 &&
    parsedBlocks[0].block_type === "heading" &&
    parsedBlocks[0].plain_text.toLowerCase() === resolvedTitle.toLowerCase()
  ) {
    parsedBlocks.shift();
  }

  // 6. Universal cover-banner promotion (NEVER fabricate from hidden social-only og:image)
  const finalRawBlocks: RawBlock[] = [];
  if (heroImageUrl && heroKey) {
    const firstIsMatchingHero =
      parsedBlocks.length > 0 &&
      parsedBlocks[0].block_type === "image" &&
      parsedBlocks[0].media_ref !== null &&
      normalizedImageDedupKey(parsedBlocks[0].media_ref) === heroKey;

    if (firstIsMatchingHero) {
      const lead = parsedBlocks.shift()!;
      finalRawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: lead.plain_text,
        media_ref: lead.media_ref,
      });
    } else if (hasExplicitHero) {
      finalRawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: "",
        media_ref: heroImageUrl,
      });
      parsedBlocks = parsedBlocks.filter(
        (b) => !(b.block_type === "image" && b.media_ref && normalizedImageDedupKey(b.media_ref) === heroKey)
      );
    }
  }

  for (const b of parsedBlocks) {
    finalRawBlocks.push(b);
  }

  // Ensure non-empty blocks if metaDescription exists
  const hasProse = finalRawBlocks.some(
    (b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "divider"
  );
  if (!hasProse && metaDescription) {
    finalRawBlocks.push({
      block_type: "paragraph",
      level: null,
      plain_text: metaDescription,
      media_ref: null,
    });
  }

  // Trim leading/trailing dividers
  while (finalRawBlocks.length > 0 && finalRawBlocks[0].block_type === "divider") {
    finalRawBlocks.shift();
  }
  while (finalRawBlocks.length > 0 && finalRawBlocks[finalRawBlocks.length - 1].block_type === "divider") {
    finalRawBlocks.pop();
  }

  // 7. Compute locators
  const blocks: ExtractedBlock[] = await Promise.all(
    finalRawBlocks.map(async (raw, idx) => ({
      locator_id: await computeBlockLocator(idx, raw.plain_text || raw.media_ref || raw.block_type),
      position: idx,
      block_type: raw.block_type,
      level: raw.level,
      plain_text: raw.plain_text,
      media_ref: raw.media_ref,
    }))
  );

  const firstPara = blocks.find((b) => b.block_type === "paragraph" && b.plain_text.length > 0)?.plain_text;
  const rawSummary = firstPara || readabilityExcerpt || metaDescription || resolvedTitle;
  const summary = rawSummary.length > 280 ? `${rawSummary.slice(0, 277).trimEnd()}...` : rawSummary;

  return {
    title: resolvedTitle,
    authors,
    author_avatar_url: authorAvatarUrl,
    summary,
    hero_image_url: heroImageUrl,
    published_at: publishedAt,
    estimated_reading_minutes: estimateReadingMinutes(finalRawBlocks),
    blocks,
  };
}

async function fetchHtmlWithTimeout(targetUrl: string): Promise<{ html: string; effectiveUrl: string }> {
  const parsed = new URL(targetUrl);
  const isWeChat = parsed.hostname.toLowerCase().includes("weixin.qq.com");
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);

  try {
    const resp = await fetch(targetUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": isWeChat ? MOBILE_USER_AGENT : DESKTOP_USER_AGENT,
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language": isWeChat ? "zh-CN,zh;q=0.9,en;q=0.8" : "en-US,en;q=0.9,zh-CN;q=0.8",
        "Cache-Control": "no-cache",
      },
    });

    if (!resp.ok) {
      throw new HttpStatusError(resp.status);
    }

    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    if (
      contentType.includes("application/rss+xml") ||
      contentType.includes("application/atom+xml") ||
      contentType.startsWith("audio/") ||
      contentType.startsWith("video/") ||
      contentType.startsWith("image/") ||
      contentType.includes("application/pdf")
    ) {
      throw new UnsupportedContentTypeError(contentType);
    }

    const buffer = await resp.arrayBuffer();
    if (buffer.byteLength === 0) {
      throw new Error("Empty response body");
    }
    if (buffer.byteLength > MAX_HTML_BYTES) {
      throw new Error("Response exceeds maximum allowed HTML size");
    }

    let html = new TextDecoder("utf-8", { fatal: false }).decode(buffer);
    // Re-decode GBK/GB18030 if explicitly declared
    const charsetMatch =
      contentType.match(/charset=([\w-]+)/i) ||
      html.slice(0, 2048).match(/<meta[^>]+charset=["']?([\w-]+)/i);
    const charset = charsetMatch?.[1]?.toLowerCase();
    if (charset && (charset === "gbk" || charset === "gb2312" || charset === "gb18030")) {
      try {
        html = new TextDecoder("gb18030", { fatal: false }).decode(buffer);
      } catch {
        // Keep UTF-8 fallback if gb18030 is unavailable
      }
    }

    return {
      html,
      effectiveUrl: resp.url || targetUrl,
    };
  } finally {
    clearTimeout(timer);
  }
}

class HttpStatusError extends Error {
  status: number;
  constructor(status: number) {
    super(`Upstream returned HTTP ${status}`);
    this.status = status;
  }
}

class UnsupportedContentTypeError extends Error {
  contentType: string;
  constructor(contentType: string) {
    super(`Unsupported content type: ${contentType}`);
    this.contentType = contentType;
  }
}

const EXA_CONTENTS_TIMEOUT_MS = 15_000;
const FIRECRAWL_SCRAPE_TIMEOUT_MS = 20_000;
const MIN_RICH_TEXT_BLOCKS = 3;
const MIN_RICH_TOTAL_CHARS = 300;

function measureExtractionRichness(result: WebExtractResponse | null): {
  textBlockCount: number;
  totalChars: number;
} {
  if (!result) return { textBlockCount: 0, totalChars: 0 };
  let textBlockCount = 0;
  let totalChars = 0;
  for (const b of result.blocks) {
    if (b.block_type === "image" || b.block_type === "cover" || b.block_type === "divider") {
      continue;
    }
    const len = b.plain_text.trim().length;
    if (len > 0) {
      textBlockCount += 1;
      totalChars += len;
    }
  }
  return { textBlockCount, totalChars };
}

function isThinExtraction(result: WebExtractResponse | null): boolean {
  const { textBlockCount, totalChars } = measureExtractionRichness(result);
  return textBlockCount < MIN_RICH_TEXT_BLOCKS || totalChars < MIN_RICH_TOTAL_CHARS;
}

function pickRicherExtraction(
  current: WebExtractResponse | null,
  candidate: WebExtractResponse | null
): WebExtractResponse | null {
  if (!candidate) return current;
  if (!current) return candidate;
  const curStats = measureExtractionRichness(current);
  const candStats = measureExtractionRichness(candidate);
  if (candStats.totalChars > curStats.totalChars) return candidate;
  if (candStats.totalChars === curStats.totalChars && candStats.textBlockCount > curStats.textBlockCount) {
    return candidate;
  }
  return current;
}

async function buildExtractResponseFromMarkdown(params: {
  markdown: string;
  effectiveUrl: string;
  provider: ExtractorProvider;
  title?: string | null;
  authors?: string[];
  description?: string | null;
  heroImageUrl?: string | null;
  publishedAt?: string | null;
}): Promise<WebExtractResponse | null> {
  const formatted = formatMarkdownToContentBlocks(params.markdown, params.effectiveUrl);
  if (formatted.length === 0) return null;

  const parsedUrl = new URL(params.effectiveUrl);
  const cleanHost = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");

  const firstHeading = formatted.find((b) => b.block_type === "heading")?.plain_text || null;
  const resolvedTitle =
    (params.title ? cleanTextWhitespace(params.title) : null) ||
    firstHeading ||
    cleanFallbackTitle(params.effectiveUrl);

  const rawBlocks: RawBlock[] = formatted.map((b) => ({
    block_type: b.block_type,
    level: b.level,
    plain_text: b.plain_text,
    media_ref: b.media_ref,
  }));

  // Drop duplicate leading heading matching the article title
  if (
    rawBlocks.length > 0 &&
    rawBlocks[0].block_type === "heading" &&
    rawBlocks[0].plain_text.toLowerCase() === resolvedTitle.toLowerCase()
  ) {
    rawBlocks.shift();
  }

  const resolvedHero = resolveHttpUrl(params.heroImageUrl, params.effectiveUrl);
  const blocks: ExtractedBlock[] = await Promise.all(
    rawBlocks.map(async (raw, idx) => ({
      locator_id: await computeBlockLocator(idx, raw.plain_text || raw.media_ref || raw.block_type),
      position: idx,
      block_type: raw.block_type,
      level: raw.level,
      plain_text: raw.plain_text,
      media_ref: raw.media_ref,
    }))
  );

  const firstPara = blocks.find((b) => b.block_type === "paragraph" && b.plain_text.length > 0)?.plain_text;
  const rawSummary = firstPara || (params.description ? cleanTextWhitespace(params.description) : "") || resolvedTitle;
  const summary = rawSummary.length > 280 ? `${rawSummary.slice(0, 277).trimEnd()}...` : rawSummary;

  const authors = (params.authors || [])
    .map((a) => cleanTextWhitespace(a))
    .filter(Boolean);

  return {
    title: resolvedTitle,
    authors: authors.length > 0 ? authors : cleanHost ? [cleanHost] : [],
    author_avatar_url: null,
    summary,
    hero_image_url: resolvedHero,
    published_at: parseIsoDate(params.publishedAt),
    estimated_reading_minutes: estimateReadingMinutes(rawBlocks),
    blocks,
    extractor_provider: params.provider,
  };
}

function mergeFallbackMetadata(
  base: WebExtractResponse,
  meta: {
    title?: string | null;
    authors?: string[];
    description?: string | null;
    heroImageUrl?: string | null;
    publishedAt?: string | null;
  },
  provider: ExtractorProvider
): WebExtractResponse {
  return {
    ...base,
    title: base.title || (meta.title ? cleanTextWhitespace(meta.title) : base.title),
    authors: base.authors.length > 0 ? base.authors : meta.authors && meta.authors.length > 0 ? meta.authors : base.authors,
    hero_image_url: base.hero_image_url || meta.heroImageUrl || null,
    published_at: base.published_at || parseIsoDate(meta.publishedAt),
    extractor_provider: provider,
  };
}

async function fetchExaContentsFallback(
  targetUrl: string,
  apiKey: string
): Promise<WebExtractResponse | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXA_CONTENTS_TIMEOUT_MS);

  try {
    const resp = await fetch("https://api.exa.ai/contents", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        "x-api-key": apiKey,
      },
      body: JSON.stringify({
        urls: [targetUrl],
        text: true,
      }),
    });
    if (!resp.ok) return null;

    const data = (await resp.json()) as {
      results?: Array<{
        url?: string;
        title?: string;
        author?: string;
        publishedDate?: string;
        image?: string;
        text?: string;
      }>;
    };
    const item = data.results?.[0];
    if (!item?.text?.trim()) return null;

    const authors = item.author
      ? item.author
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter(Boolean)
      : [];

    return buildExtractResponseFromMarkdown({
      markdown: item.text,
      effectiveUrl: item.url || targetUrl,
      provider: "exa_contents",
      title: item.title,
      authors,
      heroImageUrl: item.image,
      publishedAt: item.publishedDate,
    });
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchFirecrawlFallback(
  targetUrl: string,
  apiKey: string
): Promise<WebExtractResponse | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FIRECRAWL_SCRAPE_TIMEOUT_MS);

  try {
    const resp = await fetch("https://api.firecrawl.dev/v1/scrape", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        Authorization: `Bearer ${apiKey}`,
      },
      body: JSON.stringify({
        url: targetUrl,
        formats: ["markdown", "html"],
        onlyMainContent: true,
      }),
    });
    if (!resp.ok) return null;

    const payload = (await resp.json()) as {
      success?: boolean;
      data?: {
        markdown?: string;
        html?: string;
        metadata?: {
          title?: string;
          description?: string;
          author?: string;
          ogImage?: string;
          publishedTime?: string;
          sourceURL?: string;
        };
      };
    };
    const data = payload.data;
    if (!data) return null;

    const effectiveUrl = data.metadata?.sourceURL || targetUrl;
    const authors = data.metadata?.author
      ? data.metadata.author
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter(Boolean)
      : [];
    const meta = {
      title: data.metadata?.title,
      authors,
      description: data.metadata?.description,
      heroImageUrl: data.metadata?.ogImage,
      publishedAt: data.metadata?.publishedTime,
    };

    let best: WebExtractResponse | null = null;
    if (data.html?.trim()) {
      try {
        const fromHtml = await extractArticleFromHtml(data.html, effectiveUrl);
        best = mergeFallbackMetadata(fromHtml, meta, "firecrawl");
      } catch {
        // Fall through to markdown formatter
      }
    }
    if (isThinExtraction(best) && data.markdown?.trim()) {
      const fromMd = await buildExtractResponseFromMarkdown({
        markdown: data.markdown,
        effectiveUrl,
        provider: "firecrawl",
        ...meta,
      });
      best = pickRicherExtraction(best, fromMd);
    }
    return best;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchApifyCrawlerFallback(
  targetUrl: string,
  env: ExtractEnv
): Promise<WebExtractResponse | null> {
  const crawled = await runApifyWebsiteCrawler(targetUrl, env);
  if (!crawled) return null;

  const effectiveUrl = crawled.url || targetUrl;
  const authors = crawled.author
    ? crawled.author
        .split(",")
        .map((s) => cleanTextWhitespace(s))
        .filter(Boolean)
    : [];
  const meta = {
    title: crawled.title,
    authors,
    description: crawled.description,
    heroImageUrl: crawled.hero_image_url,
    publishedAt: crawled.published_at,
  };

  let best: WebExtractResponse | null = null;
  if (crawled.html?.trim()) {
    try {
      const fromHtml = await extractArticleFromHtml(crawled.html, effectiveUrl);
      best = mergeFallbackMetadata(fromHtml, meta, "apify_crawler");
    } catch {
      // Fall through to markdown formatter
    }
  }
  if (isThinExtraction(best) && crawled.markdown?.trim()) {
    const fromMd = await buildExtractResponseFromMarkdown({
      markdown: crawled.markdown,
      effectiveUrl,
      provider: "apify_crawler",
      ...meta,
    });
    best = pickRicherExtraction(best, fromMd);
  }
  return best;
}

function buildBlocklistedResponse(
  domain: string,
  url: string,
  env?: ExtractEnv,
  ctx?: ExecutionContext
): Response {
  const cleanDomain = domain.toLowerCase().replace(/^www\./, "");
  capturePostHogEvent(
    env,
    "extraction_blocklisted",
    {
      domain: cleanDomain,
      url,
      access_state: "paywall_preview",
    },
    ctx
  );
  return Response.json(
    {
      code: "DOMAIN_BLOCKLISTED",
      access_state: "paywall_preview",
      domain: cleanDomain,
      message:
        "This publication is on the extraction blocklist. Open the original page in Safari to read with your subscription.",
    },
    {
      status: 451,
      headers: {
        "Cache-Control": "no-store",
      },
    }
  );
}

export async function handleWebExtract(
  request: Request,
  env?: ExtractEnv,
  ctx?: ExecutionContext
): Promise<Response> {
  try {
    const body = (await request.json()) as { url?: string; html?: string };
    const rawUrl = (body.url || "").trim();
    if (!rawUrl) {
      return Response.json({ code: "INVALID_REQUEST", message: "url is required" }, { status: 400 });
    }

    let parsedUrl: URL;
    try {
      parsedUrl = new URL(rawUrl);
    } catch {
      return Response.json({ code: "INVALID_URL", message: "Invalid url format" }, { status: 400 });
    }

    if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") {
      return Response.json({ code: "INVALID_URL", message: "Only http and https URLs are supported" }, { status: 400 });
    }

    // Check Domain Blocklist FIRST — zero HTTP fetches or scraping attempts!
    if (isBlocklistedDomain(parsedUrl.hostname, env?.EXTRACTION_BLOCKLIST_EXTRA)) {
      return buildBlocklistedResponse(parsedUrl.hostname, parsedUrl.toString(), env, ctx);
    }

    const suppliedHtml = typeof body.html === "string" ? body.html : "";
    let effectiveUrl = parsedUrl.toString();

    if (!suppliedHtml.trim() && isPrivateOrBlockedHost(parsedUrl.hostname)) {
      return Response.json({ code: "FORBIDDEN_HOST", message: "Private or loopback host is not allowed" }, { status: 400 });
    }

    // Stage 1: Existing linkedom/worker + @mozilla/readability DOM extractor
    let stage1Result: WebExtractResponse | null = null;
    let stage1Error: unknown = null;

    try {
      let html = suppliedHtml;
      if (!html.trim()) {
        const fetched = await fetchHtmlWithTimeout(effectiveUrl);
        html = fetched.html;
        effectiveUrl = fetched.effectiveUrl;

        // Also enforce blocklist if a redirect landed on a blocklisted domain
        const redirectedHost = extractNormalizedHostname(effectiveUrl);
        if (isBlocklistedDomain(redirectedHost, env?.EXTRACTION_BLOCKLIST_EXTRA)) {
          return buildBlocklistedResponse(redirectedHost, effectiveUrl, env, ctx);
        }
      }

      // Reject RSS/Atom XML payloads so clients fall back to feed parser
      const headSnippet = html.slice(0, 600).trim().toLowerCase();
      if (
        (headSnippet.startsWith("<?xml") || headSnippet.startsWith("<rss") || headSnippet.startsWith("<feed")) &&
        (headSnippet.includes("<rss") || headSnippet.includes("<feed") || headSnippet.includes("<channel"))
      ) {
        return Response.json(
          { code: "UNSUPPORTED_CONTENT_TYPE", message: "RSS/Atom feed should be parsed by feed extractor" },
          { status: 422 }
        );
      }

      const domExtracted = await extractArticleFromHtml(html, effectiveUrl);
      stage1Result = {
        ...domExtracted,
        extractor_provider: "dom_readability",
      };
    } catch (err) {
      if (err instanceof UnsupportedContentTypeError) {
        throw err;
      }
      stage1Error = err;
    }

    // Lawful Fallback Waterfall when Stage 1 fails or yields thin content on a non-blocklisted URL
    let bestResult: WebExtractResponse | null = stage1Result;
    const skippedProviders: string[] = [];

    if (isThinExtraction(bestResult) && !suppliedHtml.trim()) {
      // Stage 2a: Exa Contents
      const exaKey = (env?.EXA_API_KEY || "").trim();
      if (!exaKey) {
        skippedProviders.push("exa_contents");
      } else {
        const exaResult = await fetchExaContentsFallback(effectiveUrl, exaKey);
        bestResult = pickRicherExtraction(bestResult, exaResult);
      }

      // Stage 2b: Firecrawl Scrape
      if (isThinExtraction(bestResult)) {
        const firecrawlKey = (env?.FIRECRAWL_API_KEY || "").trim();
        if (!firecrawlKey) {
          skippedProviders.push("firecrawl");
        } else {
          const firecrawlResult = await fetchFirecrawlFallback(effectiveUrl, firecrawlKey);
          bestResult = pickRicherExtraction(bestResult, firecrawlResult);
        }
      }

      // Stage 3: Apify Website Content Crawler
      if (isThinExtraction(bestResult)) {
        const apifyToken = (env?.APIFY_API_TOKEN || "").trim();
        if (!apifyToken) {
          skippedProviders.push("apify_crawler");
        } else {
          const apifyResult = await fetchApifyCrawlerFallback(effectiveUrl, env!);
          bestResult = pickRicherExtraction(bestResult, apifyResult);
        }
      }
    }

    if (!bestResult) {
      if (stage1Error instanceof HttpStatusError) {
        return Response.json(
          {
            code: "UPSTREAM_HTTP_ERROR",
            status: stage1Error.status,
            message: stage1Error.message,
            skipped_providers: skippedProviders,
          },
          { status: 502 }
        );
      }
      throw stage1Error ?? new Error("Extraction failed across all configured providers");
    }

    const finalPayload: WebExtractResponse = {
      ...bestResult,
      extractor_provider: bestResult.extractor_provider || "dom_readability",
      ...(skippedProviders.length > 0 ? { skipped_providers: skippedProviders } : {}),
    };

    const hasCoverBlock = finalPayload.blocks.some((b) => b.block_type === "cover");
    if (!finalPayload.hero_image_url && !hasCoverBlock) {
      capturePostHogEvent(
        env,
        "article_cover_missing",
        {
          domain: parsedUrl.hostname.toLowerCase().replace(/^www\./, ""),
          url: effectiveUrl,
          has_inline_images: finalPayload.blocks.some((b) => b.block_type === "image"),
          block_count: finalPayload.blocks.length,
          extractor_provider: finalPayload.extractor_provider,
        },
        ctx
      );
    }

    return Response.json(finalPayload, {
      status: 200,
      headers: {
        "Cache-Control": "no-store",
      },
    });
  } catch (err) {
    if (err instanceof HttpStatusError) {
      return Response.json(
        { code: "UPSTREAM_HTTP_ERROR", status: err.status, message: err.message },
        { status: 502 }
      );
    }
    if (err instanceof UnsupportedContentTypeError) {
      return Response.json(
        { code: "UNSUPPORTED_CONTENT_TYPE", content_type: err.contentType, message: err.message },
        { status: 422 }
      );
    }
    return Response.json(
      { code: "EXTRACT_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}
