import "./dom-parser-shim";
import Defuddle from "defuddle/full";
import { parseHTML } from "linkedom/worker";
import MarkdownIt, { type Token } from "markdown-it";
import { markInlineCode } from "./markdown-code";

export const MARKDOWN_V1_SCHEMA_VERSION = 1 as const;
export const MARKDOWN_V1_CONTENT_FORMAT = "markdown_v1" as const;
export const MARKDOWN_V1_DIALECT = "gfm+math+footnotes+controlled-html" as const;
export const MARKDOWN_V1_OFFSET_ENCODING = "utf16" as const;

const EMPTY_PLAIN_TEXT_PLACEHOLDER = "\u200b";

export type MarkdownBlockType =
  | "heading"
  | "paragraph"
  | "blockquote"
  | "list_item"
  | "code"
  | "table"
  | "formula"
  | "image"
  | "cover"
  | "video"
  | "tweet"
  | "divider";

export type MarkdownRichSpanKind = "bold" | "italic" | "code" | "strike" | "link";

export interface MarkdownRichSpan {
  start: number;
  end: number;
  kind: MarkdownRichSpanKind;
  href: string | null;
}

export interface MarkdownSidecarBlock {
  locator_id: string;
  position: number;
  block_type: MarkdownBlockType;
  level?: number | null;
  md_start?: number;
  md_end?: number;
  plain_text_sha256?: string;
  media_ref?: string | null;
  caption?: string | null;
  alt?: string | null;
  media_meta?: Record<string, unknown> | null;
  rich_spans?: MarkdownRichSpan[];
  legacy_v1_locator_id?: string | null;
}

export interface MarkdownSidecar {
  schema_version: 1;
  content_format: "markdown_v1";
  dialect: "gfm+math+footnotes+controlled-html";
  offset_encoding: "utf16";
  content_sha256: string;
  blocks: MarkdownSidecarBlock[];
  locator_aliases?: Record<string, string>;
}

export interface CanonicalMarkdownBlock {
  locator_id: string;
  position: number;
  block_type: MarkdownBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
  md_start?: number;
  md_end?: number;
  md_fragment?: string;
  type?: "video";
  text?: string;
  image_url?: string | null;
  poster?: string | null;
  video_url?: string | null;
  embed_url?: string | null;
  duration_seconds?: number | null;
  provider?: string | null;
}

export interface CanonicalMarkdownDocument {
  schema_version: 1;
  content_format: "markdown_v1";
  dialect: "gfm+math+footnotes+controlled-html";
  offset_encoding: "utf16";
  markdown_body: string;
  content_sha256: string;
  sidecar: MarkdownSidecar;
  blocks: CanonicalMarkdownBlock[];
}

export interface FigureCaptionEntry {
  url: string;
  caption: string;
  alt: string;
}

export interface ParseMarkdownOptions {
  baseUrl?: string;
  splitInlineImages?: boolean;
}

export interface HtmlToCanonicalMarkdownOptions {
  figureCaptions?: Map<string, FigureCaptionEntry>;
  tightenCjkSpacing?: boolean;
  preserveLeadingH1?: boolean;
}

export interface LegacyBlockInput {
  locator_id?: string;
  position?: number;
  block_type: string;
  level?: number | null;
  plain_text: string;
  media_ref?: string | null;
  rich_spans?: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
  type?: "video";
  text?: string;
  image_url?: string | null;
  poster?: string | null;
  video_url?: string | null;
  embed_url?: string | null;
  duration_seconds?: number | null;
  provider?: string | null;
}

export interface MarkdownMarkerIntegrityResult {
  ok: boolean;
  reason?: string;
}

type DefuddleWithMarkdownCtor = typeof Defuddle & {
  createMarkdownContent?: (content: string, url: string) => string;
};

const ALLOWED_BLOCK_TYPES = new Set<MarkdownBlockType>([
  "heading",
  "paragraph",
  "blockquote",
  "list_item",
  "code",
  "table",
  "formula",
  "image",
  "cover",
  "video",
  "tweet",
  "divider",
]);

const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

const textEncoder = new TextEncoder();

/**
 * Pure-TypeScript FIPS 180-4 SHA-256 hex digest (zero Node built-ins, Workers-safe, synchronous).
 */
export function sha256HexSync(input: string): string {
  const bytes = textEncoder.encode(input);
  const bitLen = bytes.length * 8;
  const totalLen = Math.ceil((bytes.length + 9) / 64) * 64;
  const padded = new Uint8Array(totalLen);
  padded.set(bytes);
  padded[bytes.length] = 0x80;

  const view = new DataView(padded.buffer);
  const hiBits = Math.floor(bitLen / 0x100000000);
  const loBits = bitLen >>> 0;
  view.setUint32(totalLen - 8, hiBits, false);
  view.setUint32(totalLen - 4, loBits, false);

  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;

  const w = new Uint32Array(64);
  for (let offset = 0; offset < totalLen; offset += 64) {
    for (let i = 0; i < 16; i += 1) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i += 1) {
      const s0 =
        ((w[i - 15] >>> 7) | (w[i - 15] << 25)) ^
        ((w[i - 15] >>> 18) | (w[i - 15] << 14)) ^
        (w[i - 15] >>> 3);
      const s1 =
        ((w[i - 2] >>> 17) | (w[i - 2] << 15)) ^
        ((w[i - 2] >>> 19) | (w[i - 2] << 13)) ^
        (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }

    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;

    for (let i = 0; i < 64; i += 1) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) >>> 0;
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }

  return [h0, h1, h2, h3, h4, h5, h6, h7]
    .map((word) => word.toString(16).padStart(8, "0"))
    .join("");
}

export function computeCanonicalBlockLocator(
  position: number,
  plainText: string,
  mediaRef: string | null = null,
  blockType: string = "paragraph"
): string {
  const seed = plainText || mediaRef || blockType;
  const normalized = seed.trim().split(/\s+/).filter(Boolean).join(" ");
  const hex = sha256HexSync(normalized).slice(0, 8);
  return `blk_v1_${String(position).padStart(4, "0")}_${hex}`;
}

export function normalizeImageLookupKey(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    const path = u.pathname.replace(/\/+$/, "");
    const key = u.hostname.toLowerCase().replace(/^www\./, "") + path;
    // A single optimizer endpoint serves different images. Size and quality
    // parameters describe renditions, while the source identifies the asset.
    const source = path === "/.netlify/images" || path === "/_next/image"
      ? u.searchParams.get("url") : null;
    return source ? key + "?url=" + encodeURIComponent(source) : key;
  } catch {
    return urlStr.trim().toLowerCase();
  }
}

export function sanitizeLinkHref(rawHref: string | null | undefined, baseUrl?: string): string | null {
  if (!rawHref) return null;
  const cleaned = rawHref.replace(/[\u0000-\u001f\u007f]/g, "").trim();
  if (!cleaned) return null;

  const lowerCompact = cleaned.replace(/\s+/g, "").toLowerCase();
  if (
    lowerCompact.startsWith("javascript:") ||
    lowerCompact.startsWith("vbscript:") ||
    lowerCompact.startsWith("data:") ||
    lowerCompact.startsWith("blob:") ||
    lowerCompact.startsWith("file:")
  ) {
    return null;
  }

  if (lowerCompact.startsWith("mailto:")) {
    return cleaned;
  }

  const candidate = cleaned.startsWith("//") ? `https:${cleaned}` : cleaned;
  try {
    const parsed = baseUrl ? new URL(candidate, baseUrl) : new URL(candidate);
    if (parsed.protocol === "http:" || parsed.protocol === "https:" || parsed.protocol === "mailto:") {
      return parsed.toString();
    }
    return null;
  } catch {
    return null;
  }
}

export function sanitizeMediaUrl(rawUrl: string | null | undefined, baseUrl?: string): string | null {
  if (!rawUrl) return null;
  const cleaned = rawUrl
    .replace(/[\u0000-\u001f\u007f]/g, "")
    .trim()
    .replace(/^<|>$/g, "");
  if (!cleaned) return null;

  const lowerCompact = cleaned.replace(/\s+/g, "").toLowerCase();
  if (
    lowerCompact.startsWith("javascript:") ||
    lowerCompact.startsWith("vbscript:") ||
    lowerCompact.startsWith("data:") ||
    lowerCompact.startsWith("blob:") ||
    lowerCompact.startsWith("mailto:") ||
    lowerCompact.startsWith("file:")
  ) {
    return null;
  }

  const candidate = cleaned.startsWith("//") ? `https:${cleaned}` : cleaned;
  try {
    const parsed = baseUrl ? new URL(candidate, baseUrl) : new URL(candidate);
    if (parsed.protocol === "http:" || parsed.protocol === "https:") {
      return parsed.toString();
    }
    return null;
  } catch {
    return null;
  }
}

// Figure metadata may follow a rendition of the same asset, not just another
// image on the same CDN path. Keep all unrecognized query values and URL order.
export function figureRenditionKey(rawUrl: string): string | null {
  try {
    const url = new URL(rawUrl);
    const optimizer = url.pathname === "/.netlify/images" || url.pathname === "/_next/image";
    const dimensions = optimizer ? ["w", "width", "h", "height", "q", "quality"] : ["w", "width", "h", "height"];
    for (const name of dimensions) {
      const values = url.searchParams.getAll(name);
      if (values.length === 1 && /^[1-9][0-9]{0,5}$/.test(values[0])) url.searchParams.delete(name);
    }
    // Query residue like quality or output format does not identify the asset.
    // Optimizers need their source URL, even when a rendition has extra options.
    const selectors = optimizer ? ["url"] : ["asset", "id", "src", "url"];
    const hasSource = selectors.some(name => {
      const values = url.searchParams.getAll(name);
      return values.length === 1 && values[0].trim().length > 0;
    });
    if (!hasSource && (optimizer || !/\.(?:avif|gif|jpe?g|png|svg|webp)$/i.test(url.pathname))) return null;
    return url.href;
  } catch {
    return null;
  }
}

function cleanWhitespace(raw: string): string {
  return raw
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200d\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function createMarkdownParser() {
  const parser = new MarkdownIt({
    html: false,
    linkify: false,
    typographer: false,
  });
  parser.enable(["table", "strikethrough"]);
  // Parse all CommonMark links syntactically so unsafe schemes (`javascript:`, `data:`)
  // are stripped from `rich_spans` while preserving clean anchor text (conf-04).
  parser.validateLink = () => true;
  return parser;
}

const CANONICAL_MD_PARSER = createMarkdownParser();

function buildLineStartOffsets(source: string): number[] {
  const starts: number[] = [0];
  for (let i = 0; i < source.length; i += 1) {
    if (source.charCodeAt(i) === 10) {
      starts.push(i + 1);
    }
  }
  starts.push(source.length);
  return starts;
}

function sliceRangeFromMap(
  source: string,
  lineStarts: number[],
  map: [number, number] | null | undefined
): { md_start?: number; md_end?: number; md_fragment?: string } {
  if (!map || map.length < 2) return {};
  const startLine = Math.max(0, Math.min(map[0], lineStarts.length - 1));
  const endLine = Math.max(startLine, Math.min(map[1], lineStarts.length - 1));
  const mdStart = lineStarts[startLine];
  let mdEnd = lineStarts[endLine];
  while (mdEnd > mdStart && (source.charCodeAt(mdEnd - 1) === 10 || source.charCodeAt(mdEnd - 1) === 13)) {
    mdEnd -= 1;
  }
  return {
    md_start: mdStart,
    md_end: mdEnd,
    md_fragment: source.slice(mdStart, mdEnd).trim(),
  };
}

function sortRichSpans(spans: MarkdownRichSpan[]): MarkdownRichSpan[] {
  return spans.sort((a, b) => a.start - b.start || a.end - b.end || a.kind.localeCompare(b.kind));
}

function renderInlineChildren(
  children: Token[] | null | undefined,
  baseUrl?: string
): { plainText: string; richSpans: MarkdownRichSpan[] } {
  if (!children || children.length === 0) {
    return { plainText: "", richSpans: [] };
  }

  let plainText = "";
  const richSpans: MarkdownRichSpan[] = [];
  const openStack: Array<{ kind: MarkdownRichSpanKind; start: number; href: string | null }> = [];

  const popKind = (kind: MarkdownRichSpanKind): void => {
    for (let idx = openStack.length - 1; idx >= 0; idx -= 1) {
      if (openStack[idx].kind === kind) {
        const entry = openStack.splice(idx, 1)[0];
        const end = plainText.length;
        if (end > entry.start) {
          if (entry.kind === "link") {
            if (entry.href !== null) {
              richSpans.push({
                start: entry.start,
                end,
                kind: "link",
                href: entry.href,
              });
            }
          } else {
            richSpans.push({
              start: entry.start,
              end,
              kind: entry.kind,
              href: null,
            });
          }
        }
        return;
      }
    }
  };

  for (const token of children) {
    switch (token.type) {
      case "text":
      case "text_special":
        plainText += token.content;
        break;
      case "code_inline": {
        const start = plainText.length;
        plainText += token.content;
        const end = plainText.length;
        if (end > start) {
          richSpans.push({ start, end, kind: "code", href: null });
        }
        break;
      }
      case "softbreak":
        plainText += " ";
        break;
      case "hardbreak":
        plainText += "\n";
        break;
      case "strong_open":
        openStack.push({ kind: "bold", start: plainText.length, href: null });
        break;
      case "strong_close":
        popKind("bold");
        break;
      case "em_open":
        openStack.push({ kind: "italic", start: plainText.length, href: null });
        break;
      case "em_close":
        popKind("italic");
        break;
      case "s_open":
        openStack.push({ kind: "strike", start: plainText.length, href: null });
        break;
      case "s_close":
        popKind("strike");
        break;
      case "link_open": {
        const rawHref = getTokenAttrString(token, "href");
        const safeHref = sanitizeLinkHref(rawHref, baseUrl);
        openStack.push({ kind: "link", start: plainText.length, href: safeHref });
        break;
      }
      case "link_close":
        popKind("link");
        break;
      case "image": {
        const alt = extractImageAltText(token, baseUrl);
        plainText += alt;
        break;
      }
      case "html_inline":
        // Safe text handling: never execute inline HTML
        break;
      default:
        if (token.content) {
          plainText += token.content;
        }
        break;
    }
  }

  // Stored Markdown is authoritative. Rewriting text after parsing makes
  // links and highlights land on different characters when it is reopened.
  return { plainText, richSpans: sortRichSpans(richSpans) };
}

function getTokenAttrString(token: Token, name: string): string | null {
  const val = token.attrGet(name);
  if (val === null || val === undefined) return null;
  return String(val);
}

function extractImageAltText(imageToken: Token, baseUrl?: string): string {
  if (imageToken.children && imageToken.children.length > 0) {
    const rendered = renderInlineChildren(imageToken.children, baseUrl).plainText.trim();
    if (rendered) return rendered;
  }
  const content = (imageToken.content || "").trim();
  if (content) return content;
  const altAttr = (getTokenAttrString(imageToken, "alt") || "").trim();
  if (altAttr) return altAttr;
  return (getTokenAttrString(imageToken, "title") || "").trim();
}

function extractStandaloneImageFromInline(
  inlineToken: Token,
  baseUrl?: string
): { isStandalone: true; mediaRef: string | null; alt: string } | { isStandalone: false } {
  const children = (inlineToken.children || []).filter((child) => {
    if (child.type === "softbreak") return false;
    if (child.type === "text" && child.content.trim() === "") return false;
    return true;
  });

  if (children.length === 1 && children[0].type === "image") {
    const img = children[0];
    return {
      isStandalone: true,
      mediaRef: sanitizeMediaUrl(getTokenAttrString(img, "src"), baseUrl),
      alt: extractImageAltText(img, baseUrl),
    };
  }

  if (
    children.length === 3 &&
    children[0].type === "link_open" &&
    children[1].type === "image" &&
    children[2].type === "link_close"
  ) {
    const img = children[1];
    return {
      isStandalone: true,
      mediaRef: sanitizeMediaUrl(getTokenAttrString(img, "src"), baseUrl),
      alt: extractImageAltText(img, baseUrl),
    };
  }

  return { isStandalone: false };
}

interface ParsedIntermediateBlock {
  block_type: MarkdownBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
  md_start?: number;
  md_end?: number;
  md_fragment?: string;
}

interface CanonicalTableLinkCell {
  row: number;
  column: number;
  links: Array<{ id: string; start: number; end: number; href: string }>;
}

function safeTableCellHttpHref(href: string | null): string | null {
  if (!href || href.length > 2_048) return null;
  try {
    const url = new URL(href);
    if ((url.protocol !== "https:" && url.protocol !== "http:") || !url.hostname ||
        url.username || url.password) return null;
    return url.toString();
  } catch {
    return null;
  }
}

function parseTableTokens(
  tokens: Token[],
  startIndex: number,
  baseUrl: string | undefined,
  source: string,
  lineStarts: number[]
): { block: ParsedIntermediateBlock; nextIndex: number } {
  const tableOpen = tokens[startIndex];
  const headers: string[] = [];
  const rows: string[][] = [];
  const alignments: Array<"left" | "center" | "right" | null> = [];
  const linkCells: CanonicalTableLinkCell[] = [];

  let inHead = false;
  let currentRow: string[] = [];
  let idx = startIndex + 1;

  while (idx < tokens.length && tokens[idx].type !== "table_close") {
    const t = tokens[idx];
    if (t.type === "thead_open") {
      inHead = true;
    } else if (t.type === "thead_close") {
      inHead = false;
    } else if (t.type === "tr_open") {
      currentRow = [];
    } else if (t.type === "tr_close") {
      if (inHead) {
        if (headers.length === 0) {
          headers.push(...currentRow);
        } else {
          rows.push([...currentRow]);
        }
      } else if (currentRow.length > 0) {
        rows.push([...currentRow]);
      }
      currentRow = [];
    } else if (t.type === "th_open" || t.type === "td_open") {
      if (inHead && t.type === "th_open") {
        const style = (getTokenAttrString(t, "style") || "").toLowerCase();
        if (style.includes("text-align:center")) alignments.push("center");
        else if (style.includes("text-align:right")) alignments.push("right");
        else if (style.includes("text-align:left")) alignments.push("left");
        else alignments.push(null);
      }
      const next = tokens[idx + 1];
      if (next && next.type === "inline") {
        const cell = renderInlineChildren(next.children, baseUrl);
        const text = cell.plainText.trim();
        const startTrim = cell.plainText.length - cell.plainText.trimStart().length;
        const row = inHead && headers.length === 0 ? 0 : rows.length + (headers.length === 0 ? 0 : 1);
        const column = currentRow.length;
        const links: CanonicalTableLinkCell["links"] = [];
        for (const span of cell.richSpans) {
          if (span.kind !== "link") continue;
          const href = safeTableCellHttpHref(span.href);
          const start = Math.max(0, span.start - startTrim);
          const end = Math.min(text.length, span.end - startTrim);
          if (!href || end <= start || !text.slice(start, end).trim() ||
              start < (links.at(-1)?.end ?? 0)) continue;
          links.push({ id: `r${row}c${column}a${links.length}`, start, end, href });
        }
        if (links.length > 0) linkCells.push({ row, column, links });
        currentRow.push(text);
        idx += 1;
      } else {
        currentRow.push("");
      }
    }
    idx += 1;
  }

  const allRows = headers.length > 0 ? [headers, ...rows] : rows;
  const plainText = allRows.map((r) => r.join(" | ")).join("\n");
  const range = sliceRangeFromMap(source, lineStarts, tableOpen.map);

  return {
    block: {
      block_type: "table",
      level: null,
      plain_text: plainText,
      media_ref: null,
      rich_spans: [],
      media_meta: {
        headers,
        rows,
        alignments,
        ...(linkCells.length > 0 ? { cell_links_v1: linkCells } : {}),
      },
      ...range,
    },
    nextIndex: idx + 1,
  };
}

function findMatchingCloseIndex(tokens: Token[], openIndex: number, openType: string, closeType: string): number {
  let depth = 0;
  for (let i = openIndex; i < tokens.length; i += 1) {
    if (tokens[i].type === openType) depth += 1;
    else if (tokens[i].type === closeType) {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return tokens.length - 1;
}

function readStringField(obj: Record<string, unknown> | null | undefined, key: string): string | null {
  if (!obj) return null;
  const val = obj[key];
  return typeof val === "string" && val.trim().length > 0 ? val : null;
}

function readNumberField(obj: Record<string, unknown> | null | undefined, key: string): number | null {
  if (!obj) return null;
  const val = obj[key];
  return typeof val === "number" && Number.isFinite(val) ? val : null;
}

function normalizeBlockType(raw: string): MarkdownBlockType {
  if (raw === "quote") return "blockquote";
  if (ALLOWED_BLOCK_TYPES.has(raw as MarkdownBlockType)) {
    return raw as MarkdownBlockType;
  }
  return "paragraph";
}

function escapeMdAltText(raw: string): string {
  return raw.replace(/\r?\n/g, " ").replace(/([[\]\\])/g, "\\$1").trim();
}

function formatListItemMarkdown(level: number, inlineContent: string): string {
  const indent = "  ".repeat(Math.max(0, level - 1));
  const lines = inlineContent.trim().split(/\r?\n/);
  if (lines.length === 0) return `${indent}-`;
  return lines
    .map((line, idx) => (idx === 0 ? `${indent}- ${line}` : `${indent}  ${line}`))
    .join("\n");
}

function formatCodeFenceMarkdown(content: string, language: string = ""): string {
  let maxTicks = 2;
  const matches = content.match(/`+/g);
  if (matches) {
    for (const m of matches) {
      if (m.length > maxTicks) maxTicks = m.length;
    }
  }
  const fence = "`".repeat(maxTicks + 1);
  const lang = language.trim().replace(/`/g, "");
  return `${fence}${lang}\n${content}\n${fence}`;
}

export function parseMarkdownToCanonicalDocument(
  markdownBody: string,
  sidecar?: MarkdownSidecar | null,
  options?: ParseMarkdownOptions
): CanonicalMarkdownDocument {
  const source = typeof markdownBody === "string" ? markdownBody : "";
  const baseUrl = options?.baseUrl;
  const splitInlineImages = options?.splitInlineImages === true;
  const lineStarts = buildLineStartOffsets(source);
  const tokens = source.length > 0 ? CANONICAL_MD_PARSER.parse(source, {}) : [];

  const intermediate: ParsedIntermediateBlock[] = [];

  const emitParagraphToken = (
    pOpen: Token,
    inlineToken: Token,
    targetType: "paragraph" | "blockquote" | "list_item",
    level: number | null
  ): void => {
    const range = sliceRangeFromMap(source, lineStarts, pOpen.map ?? inlineToken.map);

    if (targetType === "paragraph") {
      // Standalone $$...$$ formula paragraph
      const rawTrimmed = inlineToken.content.trim();
      const mathMatch = /^\$\$([\s\S]+?)\$\$$/.exec(rawTrimmed);
      if (mathMatch && mathMatch[1].trim().length > 0) {
        const latex = mathMatch[1].trim();
        intermediate.push({
          block_type: "formula",
          level: null,
          plain_text: latex,
          media_ref: null,
          rich_spans: [],
          ...range,
          md_fragment: range.md_fragment || formatCodeFenceMarkdown(latex, "math"),
        });
        return;
      }

      // Standalone single-image paragraph
      const standaloneImg = extractStandaloneImageFromInline(inlineToken, baseUrl);
      if (standaloneImg.isStandalone) {
        if (standaloneImg.mediaRef) {
          intermediate.push({
            block_type: "image",
            level: null,
            plain_text: standaloneImg.alt,
            media_ref: standaloneImg.mediaRef,
            rich_spans: [],
            ...range,
            md_fragment: `![${escapeMdAltText(standaloneImg.alt)}](${standaloneImg.mediaRef})`,
          });
        }
        return;
      }
    }

    // Optional inline image splitting (for HTML/Markdown where images appear inline with prose or side-by-side)
    if (
      splitInlineImages &&
      inlineToken.children &&
      inlineToken.children.some((c) => c.type === "image")
    ) {
      const serializeSegmentMarkdown = (segTokens: Token[]): string => {
        const stack: Array<{ type: string; href: string | null }> = [];
        let md = "";
        for (const tok of segTokens) {
          switch (tok.type) {
            case "text":
            case "text_special":
              md += tok.content.replace(/([\\`*_{}[\]()~|<>])/g, "\\$1");
              break;
            case "code_inline": {
              const runs = tok.content.match(/`+/g);
              const ticks = "`".repeat((runs ? Math.max(...runs.map((r) => r.length)) : 0) + 1);
              const pad = tok.content.startsWith("`") || tok.content.endsWith("`") ? " " : "";
              md += `${ticks}${pad}${tok.content}${pad}${ticks}`;
              break;
            }
            case "softbreak":
              md += " ";
              break;
            case "hardbreak":
              md += "\\\n";
              break;
            case "strong_open":
              stack.push({ type: "strong", href: null });
              md += "**";
              break;
            case "strong_close":
              if (stack.at(-1)?.type === "strong") {
                stack.pop();
                md += "**";
              }
              break;
            case "em_open":
              stack.push({ type: "em", href: null });
              md += "*";
              break;
            case "em_close":
              if (stack.at(-1)?.type === "em") {
                stack.pop();
                md += "*";
              }
              break;
            case "s_open":
              stack.push({ type: "s", href: null });
              md += "~~";
              break;
            case "s_close":
              if (stack.at(-1)?.type === "s") {
                stack.pop();
                md += "~~";
              }
              break;
            case "link_open": {
              const safeHref = sanitizeLinkHref(getTokenAttrString(tok, "href"), baseUrl);
              stack.push({ type: "link", href: safeHref });
              if (safeHref) md += "[";
              break;
            }
            case "link_close": {
              const top = stack.at(-1);
              if (top?.type === "link") {
                stack.pop();
                if (top.href) md += `](${top.href})`;
              }
              break;
            }
            default:
              break;
          }
        }
        return md.trim();
      };

      let segmentTokens: Token[] = [];
      const flushSegment = (): void => {
        // Trim dangling open/close link wrappers left around a linked image
        while (segmentTokens.length > 0 && segmentTokens[segmentTokens.length - 1].type === "link_open") {
          segmentTokens.pop();
        }
        while (segmentTokens.length > 0 && segmentTokens[0].type === "link_close") {
          segmentTokens.shift();
        }
        if (segmentTokens.length === 0) return;
        const rendered = renderInlineChildren(segmentTokens, baseUrl);
        const trimmed = rendered.plainText.trim();
        if (trimmed) {
          const leadingDelta = rendered.plainText.length - rendered.plainText.trimStart().length;
          const shiftedSpans = rendered.richSpans
            .map((s) => ({
              ...s,
              start: Math.max(0, s.start - leadingDelta),
              end: Math.min(trimmed.length, s.end - leadingDelta),
            }))
            .filter((s) => s.end > s.start);
          const segMd = serializeSegmentMarkdown(segmentTokens);
          intermediate.push({
            block_type: targetType,
            level,
            plain_text: trimmed,
            media_ref: null,
            rich_spans: sortRichSpans(shiftedSpans),
            md_start: range.md_start,
            md_end: range.md_end,
            ...(segMd ? { md_fragment: targetType === "list_item" ? formatListItemMarkdown(level ?? 1, segMd) : segMd } : {}),
          });
        }
        segmentTokens = [];
      };

      for (const ch of inlineToken.children) {
        if (ch.type === "image") {
          flushSegment();
          const safeSrc = sanitizeMediaUrl(getTokenAttrString(ch, "src"), baseUrl);
          if (safeSrc) {
            const alt = extractImageAltText(ch, baseUrl);
            intermediate.push({
              block_type: "image",
              level: null,
              plain_text: alt,
              media_ref: safeSrc,
              rich_spans: [],
              md_start: range.md_start,
              md_end: range.md_end,
              md_fragment: `![${escapeMdAltText(alt)}](${safeSrc})`,
            });
          }
        } else {
          segmentTokens.push(ch);
        }
      }
      flushSegment();
      return;
    }

    const rendered = renderInlineChildren(inlineToken.children, baseUrl);
    if (rendered.plainText.trim().length > 0) {
      intermediate.push({
        block_type: targetType,
        level,
        plain_text: rendered.plainText,
        media_ref: null,
        rich_spans: rendered.richSpans,
        ...range,
        ...(targetType === "list_item"
          ? { md_fragment: formatListItemMarkdown(level ?? 1, inlineToken.content) }
          : {}),
      });
    }
  };

  const walkRange = (
    startIdx: number,
    endIdx: number,
    context: { listDepth: number; inBlockquote: boolean }
  ): void => {
    let i = startIdx;
    while (i < endIdx) {
      const token = tokens[i];

      if (token.type === "heading_open") {
        const closeIdx = findMatchingCloseIndex(tokens, i, "heading_open", "heading_close");
        const level = Math.max(1, Math.min(6, Number.parseInt(token.tag.slice(1), 10) || 1));
        const inlineTok = tokens[i + 1];
        if (inlineTok && inlineTok.type === "inline") {
          const rendered = renderInlineChildren(inlineTok.children, baseUrl);
          const range = sliceRangeFromMap(source, lineStarts, token.map ?? inlineTok.map);
          if (rendered.plainText.trim().length > 0) {
            intermediate.push({
              block_type: "heading",
              level,
              plain_text: rendered.plainText,
              media_ref: null,
              rich_spans: rendered.richSpans,
              ...range,
              md_fragment: range.md_fragment || `${"#".repeat(level)} ${inlineTok.content}`,
            });
          }
        }
        i = closeIdx + 1;
        continue;
      }

      if (token.type === "hr") {
        const range = sliceRangeFromMap(source, lineStarts, token.map);
        intermediate.push({
          block_type: "divider",
          level: null,
          plain_text: "",
          media_ref: null,
          rich_spans: [],
          ...range,
          md_fragment: "---",
        });
        i += 1;
        continue;
      }

      if (token.type === "fence" || token.type === "code_block") {
        const range = sliceRangeFromMap(source, lineStarts, token.map);
        const lang = (token.info || "").trim().split(/\s+/)[0]?.toLowerCase() || "";
        if (token.type === "fence" && (lang === "math" || lang === "latex" || lang === "tex")) {
          const latex = token.content.trim();
          intermediate.push({
            block_type: "formula",
            level: null,
            plain_text: latex,
            media_ref: null,
            rich_spans: [],
            ...range,
            md_fragment: formatCodeFenceMarkdown(latex, "math"),
          });
        } else {
          const codeText = token.content.replace(/\r?\n$/, "");
          intermediate.push({
            block_type: "code",
            level: null,
            plain_text: codeText,
            media_ref: null,
            rich_spans: [],
            media_meta: lang ? { language: lang } : null,
            ...range,
            md_fragment: formatCodeFenceMarkdown(codeText, lang),
          });
        }
        i += 1;
        continue;
      }

      if (token.type === "table_open") {
        const { block, nextIndex } = parseTableTokens(tokens, i, baseUrl, source, lineStarts);
        intermediate.push(block);
        i = nextIndex;
        continue;
      }

      if (token.type === "blockquote_open") {
        const closeIdx = findMatchingCloseIndex(tokens, i, "blockquote_open", "blockquote_close");
        const quoteRange = sliceRangeFromMap(source, lineStarts, token.map);
        let quoteText = "";
        const quoteSpans: MarkdownRichSpan[] = [];
        let quoteMdLines: string[] = [];

        const flushQuote = (): void => {
          if (quoteText.trim().length > 0) {
            intermediate.push({
              block_type: "blockquote",
              level: null,
              plain_text: quoteText,
              media_ref: null,
              rich_spans: sortRichSpans([...quoteSpans]),
              ...quoteRange,
              md_fragment:
                quoteMdLines.length > 0
                  ? quoteMdLines.map((l) => `> ${l}`).join("\n>\n")
                  : quoteRange.md_fragment,
            });
          }
          quoteText = "";
          quoteSpans.length = 0;
          quoteMdLines = [];
        };

        let j = i + 1;
        while (j < closeIdx) {
          const inner = tokens[j];
          if (inner.type === "paragraph_open") {
            const pClose = findMatchingCloseIndex(tokens, j, "paragraph_open", "paragraph_close");
            const inlineTok = tokens[j + 1];
            if (inlineTok && inlineTok.type === "inline") {
              const standaloneImg = extractStandaloneImageFromInline(inlineTok, baseUrl);
              if (standaloneImg.isStandalone) {
                flushQuote();
                if (standaloneImg.mediaRef) {
                  const pRange = sliceRangeFromMap(source, lineStarts, inner.map ?? inlineTok.map);
                  intermediate.push({
                    block_type: "image",
                    level: null,
                    plain_text: standaloneImg.alt,
                    media_ref: standaloneImg.mediaRef,
                    rich_spans: [],
                    ...pRange,
                    md_fragment: `![${escapeMdAltText(standaloneImg.alt)}](${standaloneImg.mediaRef})`,
                  });
                }
              } else {
                const rendered = renderInlineChildren(inlineTok.children, baseUrl);
                if (rendered.plainText.trim().length > 0) {
                  const offset = quoteText.length > 0 ? quoteText.length + 1 : 0;
                  if (quoteText.length > 0) quoteText += "\n";
                  quoteText += rendered.plainText;
                  for (const sp of rendered.richSpans) {
                    quoteSpans.push({
                      start: sp.start + offset,
                      end: sp.end + offset,
                      kind: sp.kind,
                      href: sp.href,
                    });
                  }
                  quoteMdLines.push(inlineTok.content.trim().replace(/\r?\n/g, "\n> "));
                }
              }
            }
            j = pClose + 1;
            continue;
          }
          if (inner.type === "blockquote_open") {
            const nestedClose = findMatchingCloseIndex(tokens, j, "blockquote_open", "blockquote_close");
            // Flatten nested blockquote paragraphs into quoteText cleanly
            for (let k = j + 1; k < nestedClose; k += 1) {
              if (tokens[k].type === "inline") {
                const rendered = renderInlineChildren(tokens[k].children, baseUrl);
                if (rendered.plainText.trim().length > 0) {
                  const offset = quoteText.length > 0 ? quoteText.length + 1 : 0;
                  if (quoteText.length > 0) quoteText += "\n";
                  quoteText += rendered.plainText;
                  for (const sp of rendered.richSpans) {
                    quoteSpans.push({
                      start: sp.start + offset,
                      end: sp.end + offset,
                      kind: sp.kind,
                      href: sp.href,
                    });
                  }
                  quoteMdLines.push(tokens[k].content.trim().replace(/\r?\n/g, "\n> "));
                }
              }
            }
            j = nestedClose + 1;
            continue;
          }
          flushQuote();
          const subClose =
            inner.type === "bullet_list_open"
              ? findMatchingCloseIndex(tokens, j, "bullet_list_open", "bullet_list_close") + 1
              : inner.type === "ordered_list_open"
                ? findMatchingCloseIndex(tokens, j, "ordered_list_open", "ordered_list_close") + 1
                : inner.type === "table_open"
                  ? findMatchingCloseIndex(tokens, j, "table_open", "table_close") + 1
                  : j + 1;
          walkRange(j, Math.min(subClose, closeIdx), {
            listDepth: context.listDepth,
            inBlockquote: true,
          });
          j = Math.max(j + 1, subClose);
        }
        flushQuote();
        i = closeIdx + 1;
        continue;
      }

      if (token.type === "bullet_list_open" || token.type === "ordered_list_open") {
        const closeType = token.type === "bullet_list_open" ? "bullet_list_close" : "ordered_list_close";
        const closeIdx = findMatchingCloseIndex(tokens, i, token.type, closeType);
        const nextDepth = context.listDepth + 1;

        let j = i + 1;
        while (j < closeIdx) {
          if (tokens[j].type === "list_item_open") {
            const liClose = findMatchingCloseIndex(tokens, j, "list_item_open", "list_item_close");
            let itemText = "";
            const itemSpans: MarkdownRichSpan[] = [];
            const itemMdParts: string[] = [];
            let itemRange: { md_start?: number; md_end?: number; md_fragment?: string } = {};

            const flushItem = (): void => {
              if (itemText.trim().length > 0) {
                intermediate.push({
                  block_type: "list_item",
                  level: nextDepth,
                  plain_text: itemText,
                  media_ref: null,
                  rich_spans: sortRichSpans([...itemSpans]),
                  md_start: itemRange.md_start,
                  md_end: itemRange.md_end,
                  md_fragment: formatListItemMarkdown(nextDepth, itemMdParts.join("\n")),
                });
              }
              itemText = "";
              itemSpans.length = 0;
              itemMdParts.length = 0;
              itemRange = {};
            };

            let k = j + 1;
            while (k < liClose) {
              const child = tokens[k];
              if (child.type === "paragraph_open") {
                const pClose = findMatchingCloseIndex(tokens, k, "paragraph_open", "paragraph_close");
                const inlineTok = tokens[k + 1];
                if (inlineTok && inlineTok.type === "inline") {
                  const standaloneImg = extractStandaloneImageFromInline(inlineTok, baseUrl);
                  if (standaloneImg.isStandalone) {
                    flushItem();
                    if (standaloneImg.mediaRef) {
                      const pRange = sliceRangeFromMap(source, lineStarts, child.map ?? inlineTok.map);
                      intermediate.push({
                        block_type: "image",
                        level: null,
                        plain_text: standaloneImg.alt,
                        media_ref: standaloneImg.mediaRef,
                        rich_spans: [],
                        ...pRange,
                        md_fragment: `![${escapeMdAltText(standaloneImg.alt)}](${standaloneImg.mediaRef})`,
                      });
                    }
                  } else {
                    const rendered = renderInlineChildren(inlineTok.children, baseUrl);
                    if (rendered.plainText.trim().length > 0) {
                      const pRange = sliceRangeFromMap(source, lineStarts, child.map ?? inlineTok.map);
                      if (itemRange.md_start === undefined) itemRange.md_start = pRange.md_start;
                      if (pRange.md_end !== undefined) itemRange.md_end = pRange.md_end;
                      const offset = itemText.length > 0 ? itemText.length + 1 : 0;
                      if (itemText.length > 0) itemText += "\n";
                      itemText += rendered.plainText;
                      for (const sp of rendered.richSpans) {
                        itemSpans.push({
                          start: sp.start + offset,
                          end: sp.end + offset,
                          kind: sp.kind,
                          href: sp.href,
                        });
                      }
                      itemMdParts.push(inlineTok.content.trim());
                    }
                  }
                }
                k = pClose + 1;
                continue;
              }
              // Nested list or nested block inside list item: flush parent item first so document order holds
              flushItem();
              const subClose =
                child.type === "bullet_list_open"
                  ? findMatchingCloseIndex(tokens, k, "bullet_list_open", "bullet_list_close") + 1
                  : child.type === "ordered_list_open"
                    ? findMatchingCloseIndex(tokens, k, "ordered_list_open", "ordered_list_close") + 1
                    : child.type === "blockquote_open"
                      ? findMatchingCloseIndex(tokens, k, "blockquote_open", "blockquote_close") + 1
                      : child.type === "table_open"
                        ? findMatchingCloseIndex(tokens, k, "table_open", "table_close") + 1
                        : k + 1;
              walkRange(k, Math.min(subClose, liClose), {
                listDepth: nextDepth,
                inBlockquote: context.inBlockquote,
              });
              k = Math.max(k + 1, subClose);
            }
            flushItem();
            j = liClose + 1;
            continue;
          }
          j += 1;
        }
        i = closeIdx + 1;
        continue;
      }

      if (token.type === "paragraph_open") {
        const closeIdx = findMatchingCloseIndex(tokens, i, "paragraph_open", "paragraph_close");
        const inlineTok = tokens[i + 1];
        if (inlineTok && inlineTok.type === "inline") {
          emitParagraphToken(
            token,
            inlineTok,
            context.inBlockquote ? "blockquote" : "paragraph",
            null
          );
        }
        i = closeIdx + 1;
        continue;
      }

      i += 1;
    }
  };

  walkRange(0, tokens.length, { listDepth: 0, inBlockquote: false });

  // Apply optional sidecar overlay cleanly (without storing or duplicating prose in sidecar)
  const sidecarByPosition = new Map<number, MarkdownSidecarBlock>();
  if (sidecar && Array.isArray(sidecar.blocks)) {
    for (const sb of sidecar.blocks) {
      if (typeof sb.position === "number") {
        sidecarByPosition.set(sb.position, sb);
      }
    }
  }

  const locatorAliases: Record<string, string> = {
    ...(sidecar?.locator_aliases || {}),
  };

  const blocks: CanonicalMarkdownBlock[] = [];
  const sidecarBlocks: MarkdownSidecarBlock[] = [];

  for (let idx = 0; idx < intermediate.length; idx += 1) {
    const raw = intermediate[idx];
    const overlay = sidecarByPosition.get(idx);

    let blockType: MarkdownBlockType = raw.block_type;
    let level: number | null = raw.level;
    let plainText = raw.plain_text;
    let mediaRef: string | null = raw.media_ref;
    let richSpans: MarkdownRichSpan[] = raw.rich_spans;
    let mediaMeta: Record<string, unknown> | null = raw.media_meta ?? null;
    let altFromSidecar: string | null | undefined;
    let legacyLocatorId: string | null | undefined;

    if (overlay) {
      const overlayType = normalizeBlockType(overlay.block_type);
      const canPromoteType =
        (overlayType === "cover" && (raw.block_type === "image" || raw.block_type === "paragraph")) ||
        (overlayType === "video" &&
          (raw.block_type === "image" || raw.block_type === "paragraph" || raw.block_type === "blockquote")) ||
        (overlayType === "tweet" && (raw.block_type === "blockquote" || raw.block_type === "paragraph"));
      if (canPromoteType) {
        blockType = overlayType;
      }
      if (
        (blockType === "heading" || blockType === "list_item") &&
        overlay.level !== undefined &&
        overlay.level !== null
      ) {
        level = overlay.level;
      }
      if (
        (blockType === "image" || blockType === "cover" || blockType === "video" || blockType === "tweet") &&
        typeof overlay.media_ref === "string" &&
        overlay.media_ref.length > 0
      ) {
        mediaRef = overlay.media_ref;
      }
      if (
        typeof overlay.caption === "string" &&
        (blockType === "cover" || blockType === "image" || blockType === "video")
      ) {
        if (overlay.caption.length > 0 || blockType === "video") {
          plainText = overlay.caption;
        }
      }
      if (typeof overlay.alt === "string") {
        altFromSidecar = overlay.alt;
      }
      // Canonical Markdown AST owns table structure and cell links; sidecar only preserves locators.
      if (blockType !== "table") {
        if (overlay.media_meta && typeof overlay.media_meta === "object") {
          mediaMeta = { ...(mediaMeta || {}), ...overlay.media_meta };
        }
        if (mediaMeta?.empty_plain_text === true || plainText === EMPTY_PLAIN_TEXT_PLACEHOLDER) {
          plainText = "";
          richSpans = [];
        } else if (
          richSpans.length === 0 &&
          Array.isArray(overlay.rich_spans) &&
          overlay.rich_spans.length > 0
        ) {
          richSpans = overlay.rich_spans;
        }
      }
      if (typeof overlay.legacy_v1_locator_id === "string" && overlay.legacy_v1_locator_id.trim()) {
        legacyLocatorId = overlay.legacy_v1_locator_id.trim();
      }
    }

    if (plainText === EMPTY_PLAIN_TEXT_PLACEHOLDER) {
      plainText = "";
      richSpans = [];
    }

    const computedLocator = computeCanonicalBlockLocator(idx, plainText, mediaRef, blockType);
    let finalLocator = computedLocator;

    if (legacyLocatorId) {
      finalLocator = legacyLocatorId;
      if (computedLocator !== finalLocator) {
        locatorAliases[computedLocator] = finalLocator;
      }
    } else if (overlay?.locator_id) {
      const overlayHash = overlay.plain_text_sha256;
      const hashValid =
        !overlayHash ||
        sha256HexSync(plainText) === overlayHash ||
        sha256HexSync(plainText).startsWith(overlayHash);
      if (hashValid) {
        finalLocator = overlay.locator_id;
        if (computedLocator !== finalLocator) {
          locatorAliases[computedLocator] = finalLocator;
        }
      }
    }

    const block: CanonicalMarkdownBlock = {
      locator_id: finalLocator,
      position: idx,
      block_type: blockType,
      level,
      plain_text: plainText,
      media_ref: mediaRef,
      rich_spans: richSpans,
      ...(mediaMeta ? { media_meta: mediaMeta } : {}),
      ...(typeof raw.md_start === "number" ? { md_start: raw.md_start } : {}),
      ...(typeof raw.md_end === "number" ? { md_end: raw.md_end } : {}),
      ...(typeof raw.md_fragment === "string" ? { md_fragment: raw.md_fragment } : {}),
    };

    if (blockType === "video") {
      const poster = readStringField(mediaMeta, "poster") ?? mediaRef;
      const imageUrl = readStringField(mediaMeta, "image_url") ?? poster;
      block.type = "video";
      block.text = plainText;
      block.poster = poster;
      block.image_url = imageUrl;
      block.video_url = readStringField(mediaMeta, "video_url");
      block.embed_url = readStringField(mediaMeta, "embed_url");
      block.duration_seconds = readNumberField(mediaMeta, "duration_seconds");
      block.provider = readStringField(mediaMeta, "provider");
    }

    blocks.push(block);

    const sb: MarkdownSidecarBlock = {
      locator_id: finalLocator,
      position: idx,
      block_type: blockType,
    };
    if (level !== null) sb.level = level;
    if (typeof raw.md_start === "number") sb.md_start = raw.md_start;
    if (typeof raw.md_end === "number") sb.md_end = raw.md_end;
    if (mediaRef) sb.media_ref = mediaRef;
    if ((blockType === "cover" || blockType === "image" || blockType === "video") && plainText) {
      sb.caption = plainText;
    }
    if (altFromSidecar) sb.alt = altFromSidecar;
    if (mediaMeta) sb.media_meta = mediaMeta;
    if (legacyLocatorId) sb.legacy_v1_locator_id = legacyLocatorId;
    sidecarBlocks.push(sb);
  }

  const contentSha256 = sha256HexSync(source);
  const builtSidecar: MarkdownSidecar = {
    schema_version: MARKDOWN_V1_SCHEMA_VERSION,
    content_format: MARKDOWN_V1_CONTENT_FORMAT,
    dialect: MARKDOWN_V1_DIALECT,
    offset_encoding: MARKDOWN_V1_OFFSET_ENCODING,
    content_sha256: contentSha256,
    blocks: sidecarBlocks,
    ...(Object.keys(locatorAliases).length > 0 ? { locator_aliases: locatorAliases } : {}),
  };

  return {
    schema_version: MARKDOWN_V1_SCHEMA_VERSION,
    content_format: MARKDOWN_V1_CONTENT_FORMAT,
    dialect: MARKDOWN_V1_DIALECT,
    offset_encoding: MARKDOWN_V1_OFFSET_ENCODING,
    markdown_body: source,
    content_sha256: contentSha256,
    sidecar: builtSidecar,
    blocks,
  };
}

function pickBestSrcsetCandidate(srcset: string | null | undefined, baseUrl: string): string | null {
  if (!srcset) return null;
  let bestUrl: string | null = null;
  let bestScore = -1;
  const parts = srcset
    .split(/,(?=\s*(?:https?:|\/\/|\/|\.\.?\/|[a-zA-Z0-9_%-]+\/|[a-zA-Z0-9_%-]+\.[a-zA-Z]{2,5}))/)
    .map((p) => p.trim())
    .filter(Boolean);
  for (const entry of parts) {
    const tokens = entry.split(/\s+/).filter(Boolean);
    if (tokens.length === 0) continue;
    const resolved = sanitizeMediaUrl(tokens[0], baseUrl);
    if (!resolved) continue;
    const descriptor = tokens[1] || "";
    let score = 0;
    const wMatch = /^(\d+)w$/i.exec(descriptor);
    const xMatch = /^(\d+(?:\.\d+)?)x$/i.exec(descriptor);
    if (wMatch) score = Number.parseInt(wMatch[1], 10);
    else if (xMatch) score = Math.round(Number.parseFloat(xMatch[1]) * 1000);
    if (score >= bestScore) {
      bestScore = score;
      bestUrl = resolved;
    }
  }
  return bestUrl;
}

function resolveDomImageUrl(img: Element, baseUrl: string): string | null {
  for (const attr of ["data-src", "data-original", "data-lazy-src", "data-actualsrc", "data-url"]) {
    const val = img.getAttribute(attr);
    const resolved = sanitizeMediaUrl(val, baseUrl);
    if (resolved) return resolved;
  }
  const parent = img.closest("picture");
  if (parent) {
    let bestNonAvif: string | null = null;
    let fallbackAvif: string | null = null;
    for (const sourceEl of Array.from(parent.querySelectorAll("source"))) {
      const typeAttr = (sourceEl.getAttribute("type") || "").toLowerCase();
      const srcset =
        sourceEl.getAttribute("data-srcset") ||
        sourceEl.getAttribute("data-srcSet") ||
        sourceEl.getAttribute("srcset") ||
        sourceEl.getAttribute("srcSet");
      const best = pickBestSrcsetCandidate(srcset, baseUrl);
      if (!best) continue;
      if (!typeAttr.includes("avif") && !/\.avif(?:[?#]|$)/i.test(best)) {
        bestNonAvif = bestNonAvif ?? best;
      } else if (!fallbackAvif) {
        fallbackAvif = best;
      }
    }
    if (bestNonAvif || fallbackAvif) return bestNonAvif ?? fallbackAvif;
  }
  const imgSrcset =
    img.getAttribute("data-srcset") ||
    img.getAttribute("data-srcSet") ||
    img.getAttribute("srcset") ||
    img.getAttribute("srcSet");
  const fromSrcset = pickBestSrcsetCandidate(imgSrcset, baseUrl);
  if (fromSrcset) return fromSrcset;
  return sanitizeMediaUrl(img.getAttribute("src"), baseUrl);
}

/**
 * Captures `<figure>/<figcaption>` metadata `(normalizedImageKey -> { url, caption, alt })`
 * BEFORE Defuddle/Turndown conversion so captions stay bound to their images instead of
 * detaching into orphan paragraphs.
 */
export function extractFigureCaptionsFromDom(
  doc: Document | Element,
  baseUrl: string = ""
): Map<string, FigureCaptionEntry> {
  const map = new Map<string, FigureCaptionEntry>();
  const figures = Array.from(doc.querySelectorAll("figure"));

  for (const figure of figures) {
    const figcaption = figure.querySelector("figcaption");
    const caption = figcaption ? cleanWhitespace(figcaption.textContent || "") : "";
    const imgs = Array.from(figure.querySelectorAll("img"));
    if (imgs.length === 0) continue;

    imgs.forEach((img, idx) => {
      const url = resolveDomImageUrl(img, baseUrl);
      if (!url) return;
      const alt = cleanWhitespace(img.getAttribute("alt") || "");
      const effectiveCaption = idx === imgs.length - 1 ? caption : "";
      const entry: FigureCaptionEntry = {
        url,
        caption: effectiveCaption,
        alt,
      };
      map.set(normalizeImageLookupKey(url), entry);
      map.set(url, entry);
    });
  }

  return map;
}

export function runDefuddleCreateMarkdown(cleanedHtml: string, baseUrl: string): string {
  const ctor = Defuddle as DefuddleWithMarkdownCtor;
  if (typeof ctor.createMarkdownContent === "function") {
    return ctor.createMarkdownContent(cleanedHtml, baseUrl);
  }
  throw new Error("defuddle/full createMarkdownContent is unavailable");
}

/**
 * Converts cleaned article HTML to canonical `markdown_v1` via Defuddle's official
 * `createMarkdownContent` + pre-Turndown `<figure>/<figcaption>` binding + `markdown-it`.
 */
/**
 * Inserts blank lines around standalone image / linked-image lines outside fenced code blocks
 * so Defuddle/Turndown single-newline outputs after lists or consecutive images never collapse
 * into lazy continuation lines or merged inline paragraphs.
 */
function separateStandaloneImagesOutsideFences(markdown: string): string {
  const lines = markdown.replace(/\r\n/g, "\n").split("\n");
  const out: string[] = [];
  let activeFenceChar: "`" | "~" | null = null;
  let activeFenceLen = 0;

  const isStandaloneImageLine = (line: string): boolean => {
    const trimmed = line.trim();
    if (!trimmed) return false;
    // Matches `![alt](url)` or `[![alt](img)](href)` (with optional title)
    return (
      /^!\[[^\n]*\]\([^\s)]+(?:\s+"[^"\n]*")?\)$/.test(trimmed) ||
      /^\[!\[[^\n]*\]\([^\s)]+(?:\s+"[^"\n]*")?\)\]\([^\s)]+(?:\s+"[^"\n]*")?\)$/.test(trimmed)
    );
  };

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const fenceMatch = line.match(/^\s{0,3}(`{3,}|~{3,})/);
    if (fenceMatch) {
      const marker = fenceMatch[1];
      const ch = marker[0] as "`" | "~";
      if (!activeFenceChar) {
        activeFenceChar = ch;
        activeFenceLen = marker.length;
      } else if (activeFenceChar === ch && marker.length >= activeFenceLen && /^\s*$/.test(line.slice(fenceMatch[0].length))) {
        activeFenceChar = null;
        activeFenceLen = 0;
      }
      out.push(line);
      continue;
    }

    if (!activeFenceChar && isStandaloneImageLine(line)) {
      if (out.length > 0 && out[out.length - 1].trim() !== "") {
        out.push("");
      }
      out.push(line.trim());
      const nextLine = i + 1 < lines.length ? lines[i + 1] : "";
      if (nextLine.trim() !== "") {
        out.push("");
      }
      continue;
    }

    out.push(line);
  }

  return out.join("\n").replace(/\n{3,}/g, "\n\n").trim();
}

// WeChat often wraps parts of the same word in separate styled spans.
// Remove layout whitespace at inline boundaries before generating Markdown,
// so a reader reopening the saved body computes the same text and link ranges.
function joinCjkInlineRuns(root: Element): void {
  const inline = new Set(["span", "a", "em", "i", "strong", "b", "u", "s", "del", "mark", "small", "font"]);
  const literal = new Set(["pre", "code", "kbd", "samp", "math", "script", "style", "textarea", "svg"]);
  const cjk = /[\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]/;
  const stack: (Node | null)[] = [root];
  const whitespace: Node[] = [];
  let previous: Node | null = null;
  while (stack.length) {
    const node = stack.pop();
    if (!node || node.nodeType === 1) {
      const tag = (node as Element | null)?.localName;
      if (!tag || !inline.has(tag)) {
        previous = null;
        whitespace.length = 0;
        if (!node || !tag || literal.has(tag)) continue;
        stack.push(null); // End the run again when leaving a block.
      }
      if (node) {
        for (let child = node.lastChild; child; child = child.previousSibling) stack.push(child);
      }
      continue;
    }
    if (node.nodeType !== 3) continue;
    const value = node.textContent ?? "";
    // Only collapsible HTML whitespace. Keep nonbreaking spaces, explicit
    // breaks, and any spacing authored inside a single text node.
    const first = value.search(/[^ \t\n\r\f]/);
    if (first < 0) {
      if (previous) whitespace.push(node);
      continue;
    }
    if (previous && cjk.test(value[first])) {
      const left = previous.textContent ?? "";
      let end = left.length;
      while (end > 0 && /[ \t\n\r\f]/.test(left[end - 1])) end--;
      if (end && cjk.test(left[end - 1])) {
        if (end < left.length) previous.textContent = left.slice(0, end);
        for (const blank of whitespace) blank.textContent = "";
        if (first) node.textContent = value.slice(first);
      }
    }
    whitespace.length = 0;
    previous = node;
  }
}

export function htmlToCanonicalMarkdown(
  cleanedHtml: string,
  baseUrl: string,
  options?: HtmlToCanonicalMarkdownOptions
): CanonicalMarkdownDocument {
  const { document: workDoc } = parseHTML(
    `<!doctype html><html><body>${cleanedHtml}</body></html>`
  );

  // Capture figure captions from cleaned DOM and merge with any untouched-DOM figure map
  const localFigures = extractFigureCaptionsFromDom(workDoc, baseUrl);
  const figureMap = new Map<string, FigureCaptionEntry>(options?.figureCaptions || []);
  for (const [k, v] of localFigures.entries()) {
    if (!figureMap.has(k) || (!figureMap.get(k)?.caption && v.caption)) {
      figureMap.set(k, v);
    }
  }

  // Ensure every image (including `<picture><source srcset>`) has an explicit `src` BEFORE
  // unwrapping any `<figure>` wrappers so parent `<picture>` elements remain intact during resolution.
  for (const img of Array.from(workDoc.querySelectorAll("img"))) {
    const resolved = resolveDomImageUrl(img, baseUrl);
    if (resolved) {
      img.setAttribute("src", resolved);
      img.removeAttribute("srcset");
      img.removeAttribute("srcSet");
      const picture = img.closest("picture");
      if (picture) {
        for (const sourceEl of Array.from(picture.querySelectorAll("source"))) {
          sourceEl.remove();
        }
      }
    }
  }

  // Bind short editorial <figcaption> directly onto its figure's <img alt> and remove the
  // detached <figcaption> node BEFORE Turndown so Defuddle outputs `![caption](url)` cleanly
  // without creating orphan caption paragraphs.
  for (const figure of Array.from(workDoc.querySelectorAll("figure"))) {
    const figcaption = figure.querySelector("figcaption");
    const imgs = Array.from(figure.querySelectorAll("img"));
    if (!figcaption || imgs.length === 0) continue;
    const caption = cleanWhitespace(figcaption.textContent || "");
    if (caption.length > 0 && caption.length <= 240) {
      const targetImg = imgs[imgs.length - 1];
      targetImg.setAttribute("alt", caption);
      figcaption.remove();
    }
  }

  // Replace image-only <figure> wrappers (never containing video/audio/iframe/svg) with
  // one <p> per <img> so Defuddle/Turndown emits separate standalone Markdown image blocks
  // and never collapses multi-image galleries or list-adjacent images into paragraphs/list items.
  for (const figure of Array.from(workDoc.querySelectorAll("figure"))) {
    if (figure.querySelector("video, audio, iframe, svg")) continue;
    const imgs = Array.from(figure.querySelectorAll("img"));
    const remainingText = cleanWhitespace(figure.textContent || "");
    if (imgs.length > 0 && remainingText.length === 0 && figure.parentNode) {
      const fragment = workDoc.createDocumentFragment();
      for (const img of imgs) {
        const p = workDoc.createElement("p");
        p.appendChild(img);
        fragment.appendChild(p);
      }
      figure.parentNode.replaceChild(fragment, figure);
    }
  }

  if (options?.tightenCjkSpacing && workDoc.body) joinCjkInlineRuns(workDoc.body);
  const preparedHtml = workDoc.body ? workDoc.body.innerHTML : cleanedHtml;
  // Pure alphanumeric sentinel (zero Markdown metacharacters like `_` that Turndown would escape)
  const h1Sentinel = "RPXPRESERVELEADINGH1SENTINEL9F3A";
  const defuddleInput = options?.preserveLeadingH1
    ? `<p>${h1Sentinel}</p>${preparedHtml}`
    : preparedHtml;
  const rawMarkdown = runDefuddleCreateMarkdown(defuddleInput, baseUrl);

  // Guard against Defuddle's Turndown error sentinel, strip alphanumeric H1 sentinel cleanly,
  // and separate standalone image lines outside fenced code blocks.
  let cleanedMarkdown = rawMarkdown.startsWith("Partial conversion completed with errors.")
    ? ""
    : rawMarkdown;
  if (options?.preserveLeadingH1 && cleanedMarkdown) {
    cleanedMarkdown = cleanedMarkdown.replace(new RegExp(`^\\s*${h1Sentinel}\\s*`), "");
  }
  const markdownBody = cleanedMarkdown
    ? separateStandaloneImagesOutsideFences(cleanedMarkdown)
    : "";

  const parsed = parseMarkdownToCanonicalDocument(markdownBody, null, {
    baseUrl,
    splitInlineImages: true,
  });

  // Index the exact original figure entries once, preserving legacy map aliases
  // used by other consumers. A rendition shared by distinct figures is ambiguous.
  const captionsByRendition = new Map<string, FigureCaptionEntry | null>();
  for (const fig of new Set(figureMap.values())) {
    const key = figureRenditionKey(fig.url);
    if (!key) continue;
    if (!captionsByRendition.has(key)) {
      captionsByRendition.set(key, fig);
    } else {
      const previous = captionsByRendition.get(key);
      if (previous && (previous.caption !== fig.caption || previous.alt !== fig.alt)) {
        captionsByRendition.set(key, null);
      }
    }
  }

  // Enrich image sidecar blocks with captured original `alt` / `caption` from `<figure>`
  for (let i = 0; i < parsed.blocks.length; i += 1) {
    const blk = parsed.blocks[i];
    const sb = parsed.sidecar.blocks[i];
    if (blk.block_type === "image" && blk.media_ref && sb) {
      const rendition = figureRenditionKey(blk.media_ref);
      const fig = figureMap.get(blk.media_ref) || (rendition ? captionsByRendition.get(rendition) : null);
      if (fig) {
        if (fig.alt && fig.alt !== blk.plain_text) {
          sb.alt = fig.alt;
        }
        if (fig.caption && !blk.plain_text) {
          blk.plain_text = fig.caption;
          sb.caption = fig.caption;
        }
      }
    }
  }

  return parsed;
}

/**
 * Validates whether an upstream HTTP response is genuine direct Markdown
 * (`text/markdown` or `text/x-markdown`, non-empty, non-HTML, non-XML, non-binary).
 */
export function isDirectMarkdownResponse(
  contentType: string | null | undefined,
  body: string
): boolean {
  if (!contentType || !/\btext\/(?:x-)?markdown\b/i.test(contentType)) {
    return false;
  }
  const trimmed = body.trim();
  if (!trimmed || trimmed.includes("\u0000")) {
    return false;
  }
  const head = trimmed.slice(0, 512).toLowerCase();
  if (
    head.startsWith("<!doctype html") ||
    head.startsWith("<html") ||
    head.startsWith("<head") ||
    head.startsWith("<body") ||
    head.startsWith("<?xml") ||
    head.startsWith("<rss") ||
    head.startsWith("<feed")
  ) {
    return false;
  }
  return true;
}

function escapeLegacyInlineMarkdown(text: string): string {
  // Escape markdown punctuation delimiters so legacy plain text round-trips verbatim
  return text.replace(/([\\`*_{}[\]()#+\-.!~|<>])/g, "\\$1");
}

function escapeLegacyParagraphLine(line: string): string {
  let escaped = escapeLegacyInlineMarkdown(line);
  // Escape leading $$ so a plain legacy paragraph never re-parses as a math formula
  if (escaped.trimStart().startsWith("$$")) {
    escaped = escaped.replace(/\$\$/g, "\\$\\$");
  }
  return escaped;
}

function commentLiteralMask(raw: string): Uint8Array | undefined {
  if (!/`|~~~|^(?: {4}|\t)/m.test(raw)) return undefined;
  const mask = new Uint8Array(raw.length);
  // Markdown uses normalized newlines. Keep offsets in the original source
  // so a CRLF does not shift the rest of the protected ranges by one.
  const lines = buildLineStartOffsets(raw.replace(/\r(?!\n)/g, "\n"));
  const tokens: Token[] = [];
  CANONICAL_MD_PARSER.block.parse(raw.replace(/\r\n?/g, "\n"), CANONICAL_MD_PARSER, {}, tokens);
  for (const token of tokens) {
    if (!token.map) continue;
    const start = lines[token.map[0]];
    const end = lines[token.map[1]];
    if (token.type === "fence" || token.type === "code_block") {
      mask.fill(1, start, end);
    } else if (token.type === "inline" || token.type === "tr_open") {
      // Table cells have no individual source maps. A row is one physical line.
      markInlineCode(raw, mask, start, end);
    }
  }
  return mask;
}

export function stripHtmlCommentsSafely(raw: string): string {
  if (!/<!--|--!?>/.test(raw)) return raw;
  const literal = commentLiteralMask(raw);
  const parts: string[] = [];
  let cursor = 0;
  let beforeComment: number | undefined;
  for (const match of raw.matchAll(/<!--|--!?>/g)) {
    if (literal?.[match.index]) continue;
    parts.push(raw.slice(cursor, match.index));
    cursor = match.index + match[0].length;
    if (match[0] === "<!--") {
      // Keep the text after an unmatched opening marker. Only discard it
      // once we see the closing delimiter, without rescanning the document.
      beforeComment ??= parts.length;
    } else if (beforeComment !== undefined) {
      parts.length = beforeComment;
      beforeComment = undefined;
    }
  }
  parts.push(raw.slice(cursor));
  return parts.join("");
}

function serializeLegacyTableMarkdown(
  plainText: string,
  mediaMeta: Record<string, unknown> | null | undefined
): string {
  const rawHeaders = Array.isArray(mediaMeta?.headers)
    ? mediaMeta.headers.map((h) => String(h ?? ""))
    : [];
  const rawRows = Array.isArray(mediaMeta?.rows)
    ? mediaMeta.rows.map((r) => (Array.isArray(r) ? r.map((c) => String(c ?? "")) : []))
    : [];

  let headers = rawHeaders;
  let rows = rawRows;

  if (headers.length === 0 && rows.length === 0) {
    const lines = plainText
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter(Boolean);
    if (lines.length > 0) {
      headers = lines[0].split(" | ").map((c) => c.trim());
      rows = lines.slice(1).map((l) => l.split(" | ").map((c) => c.trim()));
    }
  }

  const colCount = Math.max(
    headers.length,
    ...rows.map((r) => r.length),
    1
  );
  const padRow = (cells: string[]): string[] => {
    const out: string[] = [];
    for (let i = 0; i < colCount; i += 1) {
      // Legacy cells are plain strings, not publisher Markdown. Escaping all
      // inline syntax prevents converting a visible [label](url) into a link.
      const val = escapeLegacyInlineMarkdown((cells[i] ?? "").replace(/\r?\n/g, " "))
        .replace(/&/g, "\\&");
      out.push(val);
    }
    return out;
  };

  const headerLine = `| ${padRow(headers).join(" | ")} |`;
  const rawAlignments = Array.isArray(mediaMeta?.alignments) ? mediaMeta.alignments : [];
  const alignments = Array.from({ length: colCount }, (_, i) => {
    switch (rawAlignments[i]) {
      case "left": return ":---";
      case "center": return ":---:";
      case "right": return "---:";
      default: return "---";
    }
  });
  const sepLine = `| ${alignments.join(" | ")} |`;
  const bodyLines = rows.map((r) => `| ${padRow(r).join(" | ")} |`);
  return [headerLine, sepLine, ...bodyLines].join("\n");
}

export function joinMarkdownFragments(
  fragments: Array<{ block_type: MarkdownBlockType; md_fragment: string }>
): string {
  let out = "";
  for (let i = 0; i < fragments.length; i += 1) {
    const current = fragments[i];
    // Preserve leading list indentation for nested list items (`  - ...`) so markdown_body itself stays nested
    const frag =
      current.block_type === "list_item"
        ? current.md_fragment.replace(/^\r?\n+/, "").trimEnd()
        : current.md_fragment.trim();
    if (!frag.trim()) continue;
    if (!out) {
      out = frag;
      continue;
    }
    const prev = fragments[i - 1];
    const separator = prev.block_type === "list_item" && current.block_type === "list_item" ? "\n" : "\n\n";
    out += separator + frag;
  }
  return out;
}

/**
 * Deterministic, zero-network converter from canonical v1 `blocks[]` to `markdown_v1` + minimal sidecar.
 * Preserves 100% of historical `locator_id`s (via `legacy_v1_locator_id`) and media/video/tweet metadata.
 */
export function convertLegacyBlocksToMarkdown(
  legacyBlocks: ReadonlyArray<LegacyBlockInput>
): CanonicalMarkdownDocument {
  const fragments: Array<{ block_type: MarkdownBlockType; md_fragment: string }> = [];
  const draftSidecarBlocks: MarkdownSidecarBlock[] = [];

  for (let idx = 0; idx < legacyBlocks.length; idx += 1) {
    const blk = legacyBlocks[idx];
    const blockType = normalizeBlockType(blk.block_type);
    const plainText = typeof blk.plain_text === "string" ? blk.plain_text : "";
    const level = typeof blk.level === "number" ? blk.level : null;
    const mediaRef = typeof blk.media_ref === "string" && blk.media_ref.length > 0 ? blk.media_ref : null;
    const legacyLocator =
      typeof blk.locator_id === "string" && blk.locator_id.trim().length > 0
        ? blk.locator_id.trim()
        : computeCanonicalBlockLocator(idx, plainText, mediaRef, blockType);

    let mdFragment = "";
    let mediaMeta: Record<string, unknown> | null = blk.media_meta ? { ...blk.media_meta } : null;

    switch (blockType) {
      case "heading": {
        const headingLevel = Math.max(1, Math.min(6, level ?? 2));
        const singleLine = plainText.replace(/\r?\n+/g, " ").trim();
        if (singleLine) {
          mdFragment = `${"#".repeat(headingLevel)} ${escapeLegacyInlineMarkdown(singleLine)}`;
        } else {
          mdFragment = `${"#".repeat(headingLevel)} ${EMPTY_PLAIN_TEXT_PLACEHOLDER}`;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "divider": {
        mdFragment = "---";
        break;
      }
      case "code": {
        const lang = readStringField(mediaMeta, "language") || "";
        mdFragment = formatCodeFenceMarkdown(plainText, lang);
        break;
      }
      case "formula": {
        mdFragment = formatCodeFenceMarkdown(plainText.trim(), "math");
        break;
      }
      case "table": {
        mdFragment = serializeLegacyTableMarkdown(plainText, mediaMeta);
        break;
      }
      case "list_item": {
        const depth = Math.max(1, level ?? 1);
        const singleLine = plainText.replace(/\r?\n+/g, " ").trim();
        if (singleLine) {
          mdFragment = formatListItemMarkdown(depth, escapeLegacyInlineMarkdown(singleLine));
        } else {
          mdFragment = formatListItemMarkdown(depth, EMPTY_PLAIN_TEXT_PLACEHOLDER);
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "blockquote": {
        if (plainText) {
          const lines = plainText.split(/\r?\n/);
          mdFragment = lines.map((l) => `> ${escapeLegacyParagraphLine(l)}`).join("\n>\n");
        } else {
          mdFragment = `> ${EMPTY_PLAIN_TEXT_PLACEHOLDER}`;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "cover":
      case "image": {
        const safeImg = sanitizeMediaUrl(mediaRef);
        if (safeImg) {
          mdFragment = `![${escapeMdAltText(plainText)}](${safeImg})`;
        } else if (plainText) {
          mdFragment = escapeLegacyParagraphLine(plainText);
        } else {
          mdFragment = EMPTY_PLAIN_TEXT_PLACEHOLDER;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "video": {
        const poster = blk.poster ?? blk.image_url ?? readStringField(mediaMeta, "poster") ?? null;
        const videoUrl = blk.video_url ?? readStringField(mediaMeta, "video_url") ?? null;
        const embedUrl = blk.embed_url ?? readStringField(mediaMeta, "embed_url") ?? null;
        const durationSeconds =
          blk.duration_seconds ?? readNumberField(mediaMeta, "duration_seconds") ?? null;
        const provider = blk.provider ?? readStringField(mediaMeta, "provider") ?? null;

        mediaMeta = {
          ...(mediaMeta || {}),
          ...(poster ? { poster, image_url: poster } : {}),
          ...(videoUrl ? { video_url: videoUrl } : {}),
          ...(embedUrl ? { embed_url: embedUrl } : {}),
          ...(durationSeconds !== null ? { duration_seconds: durationSeconds } : {}),
          ...(provider ? { provider } : {}),
        };

        const safePoster = sanitizeMediaUrl(poster);
        const safeVideoLink = sanitizeLinkHref(embedUrl || videoUrl || mediaRef);
        if (safePoster) {
          mdFragment = `![${escapeMdAltText(plainText)}](${safePoster})`;
        } else if (safeVideoLink) {
          mdFragment = `[${escapeLegacyInlineMarkdown(plainText || "Video")}](${safeVideoLink})`;
          if (!plainText) {
            mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
          }
        } else if (plainText) {
          mdFragment = `> ${escapeLegacyParagraphLine(plainText)}`;
        } else {
          mdFragment = `> ${EMPTY_PLAIN_TEXT_PLACEHOLDER}`;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "tweet": {
        if (plainText) {
          const tweetLines = plainText.split(/\r?\n/);
          mdFragment = tweetLines.map((l) => `> ${escapeLegacyParagraphLine(l)}`).join("\n>\n");
        } else {
          mdFragment = `> ${EMPTY_PLAIN_TEXT_PLACEHOLDER}`;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
      case "paragraph":
      default: {
        if (plainText) {
          const lines = plainText.split(/\r?\n/);
          mdFragment = lines.map((l) => escapeLegacyParagraphLine(l)).join("\\\n");
        } else {
          mdFragment = EMPTY_PLAIN_TEXT_PLACEHOLDER;
          mediaMeta = { ...(mediaMeta || {}), empty_plain_text: true };
        }
        break;
      }
    }

    const position = fragments.length;
    fragments.push({ block_type: blockType, md_fragment: mdFragment });

    const sidecarEntry: MarkdownSidecarBlock = {
      locator_id: legacyLocator,
      position,
      block_type: blockType,
      legacy_v1_locator_id: legacyLocator,
    };
    if (level !== null) sidecarEntry.level = level;
    if (mediaRef) sidecarEntry.media_ref = mediaRef;
    if (blockType === "cover" || blockType === "image" || blockType === "video") {
      sidecarEntry.caption = plainText;
    }
    if (mediaMeta && Object.keys(mediaMeta).length > 0) {
      sidecarEntry.media_meta = mediaMeta;
    }
    if (Array.isArray(blk.rich_spans) && blk.rich_spans.length > 0) {
      sidecarEntry.rich_spans = blk.rich_spans;
    }
    draftSidecarBlocks.push(sidecarEntry);
  }

  const markdownBody = joinMarkdownFragments(fragments);
  const contentSha256 = sha256HexSync(markdownBody);
  const draftSidecar: MarkdownSidecar = {
    schema_version: MARKDOWN_V1_SCHEMA_VERSION,
    content_format: MARKDOWN_V1_CONTENT_FORMAT,
    dialect: MARKDOWN_V1_DIALECT,
    offset_encoding: MARKDOWN_V1_OFFSET_ENCODING,
    content_sha256: contentSha256,
    blocks: draftSidecarBlocks,
  };

  return parseMarkdownToCanonicalDocument(markdownBody, draftSidecar);
}

interface ParsedMarkdownIntegritySignals {
  links: string[];
  tables: Array<{ headerCols: number; bodyRows: number }>;
  proseText: string;
}

function inspectMarkdownIntegrityAst(text: string): ParsedMarkdownIntegritySignals {
  const tokens = CANONICAL_MD_PARSER.parse(text, {});
  const links: string[] = [];
  const tables: Array<{ headerCols: number; bodyRows: number }> = [];
  const proseParts: string[] = [];

  let inTable = false;
  let inHead = false;
  let currentHeaderCols = 0;
  let currentBodyRows = 0;

  const collectInline = (children: Token[] | null | undefined) => {
    if (!children) return;
    for (const child of children) {
      if (child.type === "link_open") {
        const href = getTokenAttrString(child, "href");
        if (href !== null) {
          links.push(href.trim());
        }
      } else if (child.type === "code_inline") {
        // Inline code spans are validated separately and excluded from prose emphasis/math scans.
      } else if (child.content) {
        proseParts.push(child.content);
      }
    }
  };

  for (const tok of tokens) {
    if (tok.type === "table_open") {
      inTable = true;
      inHead = false;
      currentHeaderCols = 0;
      currentBodyRows = 0;
    } else if (tok.type === "table_close") {
      if (inTable) {
        tables.push({ headerCols: currentHeaderCols, bodyRows: currentBodyRows });
      }
      inTable = false;
      inHead = false;
    } else if (inTable && tok.type === "thead_open") {
      inHead = true;
    } else if (inTable && tok.type === "thead_close") {
      inHead = false;
    } else if (inTable && inHead && tok.type === "th_open") {
      currentHeaderCols += 1;
    } else if (inTable && !inHead && tok.type === "tr_open") {
      currentBodyRows += 1;
    } else if (tok.type === "inline") {
      collectInline(tok.children);
    }
  }

  return { links, tables, proseText: proseParts.join("\n") };
}

/**
 * Fast predicate detecting whether a source block contains inline Markdown markers or GFM table
 * syntax that legacy plain-text `v1` translation cache entries cannot satisfy.
 */
export function hasMarkdownTranslationSyntax(text: string): boolean {
  if (!text) return false;
  if (text.includes("](") || text.includes("`") || text.includes("**") || text.includes("~~") || text.includes("$$")) {
    return true;
  }
  return /^\s*\|.+\|\s*\n\s*\|[\s:|-]+\|\s*$/m.test(text);
}

/**
 * Validates Markdown structural integrity on translated text (links including nested parentheses
 * and table cell links, GFM tables, inline code, math delimiters, and emphasis/strikethrough
 * balance) using the canonical `markdown-it` AST before emitting or writing to R2 cache.
 */
export function verifyMarkdownMarkerIntegrity(
  sourceText: string,
  translatedText: string
): MarkdownMarkerIntegrityResult {
  const src = sourceText.trim();
  const dst = translatedText.trim();
  if (!dst) {
    return { ok: false, reason: "empty_translation" };
  }

  // 1. Inline code backtick balance & preservation
  const countInlineCodeSpans = (text: string): { balanced: boolean; count: number } => {
    const cleaned = text.replace(/\\`/g, "");
    const spans = cleaned.match(/`+[^`\n]+`+/g) || [];
    const stripped = cleaned.replace(/`+[^`\n]+`+/g, "");
    const balanced = !stripped.includes("`");
    return { balanced, count: spans.length };
  };
  const srcCode = countInlineCodeSpans(src);
  const dstCode = countInlineCodeSpans(dst);
  if (srcCode.balanced && !dstCode.balanced) {
    return { ok: false, reason: "unbalanced_inline_code" };
  }
  if (srcCode.count > 0 && dstCode.count < srcCode.count) {
    return { ok: false, reason: "dropped_inline_code" };
  }

  // Strip inline code spans before inspecting unclosed links, math, and emphasis markers
  const srcNoCode = src.replace(/`+[^`\n]+`+/g, "");
  const dstNoCode = dst.replace(/`+[^`\n]+`+/g, "");

  // 2. AST-based Markdown link URL & GFM table structural verification (markdown-it)
  if (/\]\([^)\n]*$/.test(dstNoCode)) {
    return { ok: false, reason: "unclosed_markdown_link" };
  }

  const srcAst = inspectMarkdownIntegrityAst(src);
  const dstAst = inspectMarkdownIntegrityAst(dst);

  for (const dstHref of dstAst.links) {
    const lower = dstHref.replace(/\s+/g, "").toLowerCase();
    if (lower.startsWith("javascript:") || lower.startsWith("data:") || lower.startsWith("vbscript:")) {
      return { ok: false, reason: "unsafe_link_scheme" };
    }
  }

  const safeSrcLinks = srcAst.links
    .map((raw) => sanitizeLinkHref(raw))
    .filter((href): href is string => href !== null);
  if (safeSrcLinks.length > 0) {
    const dstSafeCounts = new Map<string, number>();
    for (const rawDst of dstAst.links) {
      const normalized = sanitizeLinkHref(rawDst);
      if (normalized !== null) {
        dstSafeCounts.set(normalized, (dstSafeCounts.get(normalized) ?? 0) + 1);
      }
    }
    const srcSafeCounts = new Map<string, number>();
    for (const reqHref of safeSrcLinks) {
      srcSafeCounts.set(reqHref, (srcSafeCounts.get(reqHref) ?? 0) + 1);
    }
    for (const [reqHref, needed] of srcSafeCounts.entries()) {
      if ((dstSafeCounts.get(reqHref) ?? 0) < needed) {
        return { ok: false, reason: "missing_or_corrupted_link_url" };
      }
    }
  }

  // 3. GFM Markdown table preservation (table count, header column count, body row count)
  if (srcAst.tables.length > 0) {
    if (dstAst.tables.length !== srcAst.tables.length) {
      return { ok: false, reason: "broken_markdown_table" };
    }
    for (let idx = 0; idx < srcAst.tables.length; idx += 1) {
      const sTbl = srcAst.tables[idx];
      const dTbl = dstAst.tables[idx];
      if (dTbl.headerCols !== sTbl.headerCols || dTbl.bodyRows !== sTbl.bodyRows) {
        return { ok: false, reason: "broken_markdown_table" };
      }
    }
  }

  // Strip Markdown link destinations cleanly before checking emphasis/math markers inside prose
  const stripLinkDestinations = (text: string): string => {
    let out = "";
    let i = 0;
    while (i < text.length) {
      if (text[i] === "]" && text[i + 1] === "(") {
        let j = i + 2;
        let depth = 1;
        while (j < text.length && depth > 0 && text[j] !== "\n") {
          if (text[j] === "\\") {
            j += 2;
            continue;
          }
          if (text[j] === "(") depth += 1;
          else if (text[j] === ")") depth -= 1;
          j += 1;
        }
        if (depth === 0) {
          out += "]";
          i = j;
          continue;
        }
      }
      out += text[i];
      i += 1;
    }
    return out;
  };
  const srcProse = stripLinkDestinations(srcNoCode);
  const dstProse = stripLinkDestinations(dstNoCode);

  // 4. Display & inline math delimiter balance
  const srcDisplayMath = (srcProse.match(/\$\$/g) || []).length;
  const dstDisplayMath = (dstProse.match(/\$\$/g) || []).length;
  if (srcDisplayMath % 2 === 0 && dstDisplayMath % 2 !== 0) {
    return { ok: false, reason: "unbalanced_display_math" };
  }
  if (srcDisplayMath >= 2 && dstDisplayMath < srcDisplayMath) {
    return { ok: false, reason: "dropped_display_math" };
  }

  const inlineMathRe = /\$(?!\s)(?:[^$\n\\]|\\.)+?(?<!\s)\$/g;
  const srcInlineMath = (srcProse.replace(/\$\$/g, "").match(inlineMathRe) || []).filter(
    (m) => !/^\$\d/.test(m)
  );
  const dstInlineMath = (dstProse.replace(/\$\$/g, "").match(inlineMathRe) || []).filter(
    (m) => !/^\$\d/.test(m)
  );
  if (srcInlineMath.length > 0 && dstInlineMath.length < srcInlineMath.length) {
    return { ok: false, reason: "dropped_inline_math" };
  }

  // 5. Bold (`**`) and Strikethrough (`~~`) balance & preservation
  const srcBold = (srcProse.replace(/\\\*/g, "").match(/\*\*/g) || []).length;
  const dstBold = (dstProse.replace(/\\\*/g, "").match(/\*\*/g) || []).length;
  if (srcBold % 2 === 0 && dstBold % 2 !== 0) {
    return { ok: false, reason: "unbalanced_bold_markers" };
  }
  if (srcBold >= 2 && dstBold === 0) {
    return { ok: false, reason: "dropped_bold_markers" };
  }

  const srcStrike = (srcProse.replace(/\\~/g, "").match(/~~/g) || []).length;
  const dstStrike = (dstProse.replace(/\\~/g, "").match(/~~/g) || []).length;
  if (srcStrike % 2 === 0 && dstStrike % 2 !== 0) {
    return { ok: false, reason: "unbalanced_strike_markers" };
  }
  if (srcStrike >= 2 && dstStrike === 0) {
    return { ok: false, reason: "dropped_strike_markers" };
  }

  return { ok: true };
}
