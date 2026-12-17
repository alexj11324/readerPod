/**
 * ReaderPod Canonical Newsletter MIME & Semantic Parser (Content G — Issue #38)
 *
 * Unifies Gmail OAuth (`format=full` structured MIME tree) and Cloudflare Email Routing
 * (raw RFC 822 bytes parsed via `postal-mime`, MIT-0) into a single Markdown-first
 * canonical document contract (`markdown_v1`, reusing `defuddle/full`'s official
 * `createMarkdownContent` — zero parallel HTML->Markdown converter).
 *
 * Security, Privacy & Cost Contract:
 * - Strict Zone B/C private isolation (`visibility_zone: "private"`). Never shared in Zone A Discover.
 * - Zero outbound network fetches, zero Firecrawl calls, zero LLM calls.
 * - Strips XSS vectors (`<script>`, `<style>`, `<iframe>`, `on*`, `javascript:`, `data:`),
 *   tracking pixels, hidden preheaders, and remote CSS.
 * - Unwraps email layout tables into semantic sections while preserving data tables.
 * - Preserves short clickable anchor links & real `href`s (including confirmation/action query params)
 *   without polluting visible body text or reading time with raw URLs.
 */

import "./dom-parser-shim";
import { parseHTML } from "linkedom/worker";
import PostalMime, { type Attachment as PostalAttachment, type Email as PostalEmail } from "postal-mime";
import {
  convertLegacyBlocksToMarkdown,
  htmlToCanonicalMarkdown,
  parseMarkdownToCanonicalDocument,
  type CanonicalMarkdownBlock,
} from "./markdown-content";

export const NEWSLETTER_PARSER_VERSION = "content_g_v1" as const;
export const NEWSLETTER_CONTENT_FORMAT = "markdown_v1" as const;
export const NEWSLETTER_MARKDOWN_DIALECT = "gfm+math+footnotes+controlled-html" as const;
export const MAX_INBOUND_EMAIL_BYTES = 8 * 1024 * 1024; // 8 MiB hard cap

const CJK_GLOBAL_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/g;

export type NewsletterBlockType =
  | "heading"
  | "paragraph"
  | "blockquote"
  | "list_item"
  | "image"
  | "code"
  | "table"
  | "formula"
  | "divider";

export type NewsletterRichSpanKind = "bold" | "italic" | "code" | "strike" | "link";

export interface NewsletterRichSpan {
  start: number;
  end: number;
  kind: NewsletterRichSpanKind;
  href: string | null;
}

export interface NewsletterContentBlock {
  locator_id: string;
  position: number;
  block_type: NewsletterBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans?: NewsletterRichSpan[];
}

export type NewsletterQualityStatus =
  | "ready"
  | "degraded_plain_only"
  | "degraded_empty"
  | "malformed_mime";

export interface ParsedRawMimeEmail {
  headers: Map<string, string>;
  fromName: string;
  fromAddress: string;
  subject: string;
  messageId: string | null;
  date: string | null;
  listId: string | null;
  html: string;
  plain: string;
  inlineCidMap: Map<string, { mimeType: string; filename: string | null }>;
  attachmentCount: number;
  malformedMime: boolean;
  oversized: boolean;
  fallbackReason: string | null;
}

export interface GmailMessagePartLike {
  mimeType?: string;
  filename?: string;
  headers?: Array<{ name?: string; value?: string }>;
  body?: { data?: string; size?: number; attachmentId?: string };
  parts?: GmailMessagePartLike[];
}

export interface ExtractedGmailBodies {
  html: string;
  plain: string;
  inlineCidCount: number;
  skippedHtmlAttachments: number;
}

export interface SanitizedNewsletterHtmlResult {
  safeHtml: string;
  hasDataTables: boolean;
  linkCount: number;
  imageCount: number;
  strippedTrackingPixels: number;
}

export interface NormalizedNewsletterDocument {
  id: string;
  thread_id: string | null;
  title: string;
  sender_name: string;
  sender_email: string;
  list_id: string | null;
  received_at: string;
  snippet: string;
  html_content: string;
  original_html_safe: string;
  plain_text: string;
  markdown_body: string;
  content_format: typeof NEWSLETTER_CONTENT_FORMAT;
  content_sha256: string;
  parser_version: typeof NEWSLETTER_PARSER_VERSION;
  quality_status: NewsletterQualityStatus;
  fallback_reason: string | null;
  visibility_zone: "private";
  has_data_tables: boolean;
  link_count: number;
  blocks: NewsletterContentBlock[];
  hero_image_url: string | null;
  word_count: number;
  estimated_read_minutes: number;
  source: "gmail" | "forwarding";
}

export interface NewsletterRepairRecordInput {
  parser_version?: string | null;
  content_format?: string | null;
  quality_status?: string | null;
  has_r2_original_html?: boolean;
  has_forwarding_raw_r2?: boolean;
  has_authorized_gmail_source?: boolean;
  gmail_permission_revoked?: boolean;
}

export interface NewsletterRepairEligibility {
  needs_repair: boolean;
  action:
    | "none"
    | "reparse_from_r2_original_html"
    | "reparse_from_forwarding_raw"
    | "rehydrate_from_gmail_authorized"
    | "mark_unrecoverable_revoked"
    | "mark_unrecoverable_missing_source";
  reason: string;
}

// ============================================================================
// Helpers: Hashing, Charset Decoding, Safe URL Checks
// ============================================================================

async function sha256Hex(input: string): Promise<string> {
  const encoded = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", encoded);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

function escapeHtml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function decodeCharsetBytes(bytes: Uint8Array, rawCharset: string = "utf-8"): string {
  const normalized = (rawCharset || "utf-8").trim().toLowerCase().replace(/^["']|["']$/g, "");
  try {
    return new TextDecoder(normalized || "utf-8", { fatal: false }).decode(bytes);
  } catch {
    return new TextDecoder("utf-8", { fatal: false }).decode(bytes);
  }
}

function base64UrlToBytes(input: string): Uint8Array {
  if (!input) return new Uint8Array(0);
  const normalized = input.replace(/-/g, "+").replace(/_/g, "/").replace(/\s+/g, "");
  const padding = normalized.length % 4 === 0 ? "" : "=".repeat(4 - (normalized.length % 4));
  try {
    const binary = atob(normalized + padding);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return new Uint8Array(0);
  }
}

function parseCharsetFromContentType(contentType: string | undefined): string {
  if (!contentType) return "utf-8";
  const m = /\bcharset\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s;]+))/i.exec(contentType);
  return (m?.[1] || m?.[2] || m?.[3] || "utf-8").trim();
}

function isSafeLinkHref(rawHref: string): string | null {
  const trimmed = rawHref.trim();
  if (!trimmed) return null;
  if (/^(?:javascript|vbscript|data|file):/i.test(trimmed)) return null;
  if (/^mailto:/i.test(trimmed)) return trimmed;
  try {
    const parsed = new URL(trimmed.startsWith("//") ? `https:${trimmed}` : trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    // Reject loopback/link-local SSRF targets in links
    const host = parsed.hostname.toLowerCase();
    if (
      host === "localhost" ||
      host.startsWith("127.") ||
      host.startsWith("169.254.") ||
      host === "[::1]"
    ) {
      return null;
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

// ============================================================================
// 1. Raw RFC 822 MIME Parsing via PostalMime (Cloudflare Email Routing)
// ============================================================================

export async function parseRawEmailWithPostalMime(
  rawBytes: Uint8Array,
  maxBytes: number = MAX_INBOUND_EMAIL_BYTES
): Promise<ParsedRawMimeEmail> {
  const emptyHeaders = new Map<string, string>();
  if (!rawBytes || rawBytes.byteLength === 0) {
    return {
      headers: emptyHeaders,
      fromName: "",
      fromAddress: "",
      subject: "",
      messageId: null,
      date: null,
      listId: null,
      html: "",
      plain: "",
      inlineCidMap: new Map(),
      attachmentCount: 0,
      malformedMime: true,
      oversized: false,
      fallbackReason: "empty_raw_email",
    };
  }

  const oversized = rawBytes.byteLength > maxBytes;
  const boundedBytes = oversized ? rawBytes.subarray(0, maxBytes) : rawBytes;

  let parsed: PostalEmail;
  try {
    parsed = await PostalMime.parse(boundedBytes, {
      attachmentEncoding: "base64",
      maxNestingDepth: 25,
    });
  } catch (err) {
    return {
      headers: emptyHeaders,
      fromName: "",
      fromAddress: "",
      subject: "",
      messageId: null,
      date: null,
      listId: null,
      html: "",
      plain: "",
      inlineCidMap: new Map(),
      attachmentCount: 0,
      malformedMime: true,
      oversized,
      fallbackReason: `postal_mime_error:${err instanceof Error ? err.message.slice(0, 80) : "parse_failed"}`,
    };
  }

  const headers = new Map<string, string>();
  for (const h of parsed.headers || []) {
    if (h.key && typeof h.value === "string" && !headers.has(h.key.toLowerCase())) {
      headers.set(h.key.toLowerCase(), h.value.trim());
    }
  }

  const inlineCidMap = new Map<string, { mimeType: string; filename: string | null }>();
  let attachmentCount = 0;
  for (const att of (parsed.attachments || []) as PostalAttachment[]) {
    if (att.related && att.contentId) {
      const cidKey = att.contentId.replace(/^<|>$/g, "").trim().toLowerCase();
      if (cidKey) {
        inlineCidMap.set(cidKey, {
          mimeType: (att.mimeType || "application/octet-stream").toLowerCase(),
          filename: att.filename || null,
        });
      }
    } else {
      attachmentCount += 1;
    }
  }

  const fromName = parsed.from && "name" in parsed.from ? (parsed.from.name || "").trim() : "";
  const fromAddress =
    parsed.from && "address" in parsed.from && typeof parsed.from.address === "string"
      ? parsed.from.address.trim().toLowerCase()
      : "";

  const html = typeof parsed.html === "string" ? parsed.html : "";
  const plain = typeof parsed.text === "string" ? parsed.text : "";
  const hasAnyContent = Boolean(html.trim() || plain.trim());
  const hasAnyHeader = headers.size > 0 || Boolean(parsed.subject || fromAddress);

  return {
    headers,
    fromName,
    fromAddress,
    subject: (parsed.subject || "").trim(),
    messageId: parsed.messageId ? parsed.messageId.trim() : headers.get("message-id") || null,
    date: parsed.date ? parsed.date.trim() : headers.get("date") || null,
    listId: headers.get("list-id") || null,
    html,
    plain,
    inlineCidMap,
    attachmentCount,
    malformedMime: !hasAnyHeader && !hasAnyContent,
    oversized,
    fallbackReason: oversized ? "oversized_mime_truncated" : !hasAnyContent ? "empty_mime_body" : null,
  };
}

// ============================================================================
// 2. Gmail Structured MIME Tree Extraction (Single format=full Request)
// ============================================================================

function getGmailPartHeader(part: GmailMessagePartLike, name: string): string {
  const target = name.toLowerCase();
  for (const h of part.headers || []) {
    if ((h.name || "").toLowerCase() === target && typeof h.value === "string") {
      return h.value.trim();
    }
  }
  return "";
}

export function extractGmailStructuredBodies(part: GmailMessagePartLike | undefined): ExtractedGmailBodies {
  if (!part) {
    return { html: "", plain: "", inlineCidCount: 0, skippedHtmlAttachments: 0 };
  }

  let html = "";
  let plain = "";
  let inlineCidCount = 0;
  let skippedHtmlAttachments = 0;

  const walk = (node: GmailMessagePartLike, depth: number): void => {
    if (depth > 25) return;
    const mime = (node.mimeType || "").toLowerCase();
    const disposition = getGmailPartHeader(node, "content-disposition").toLowerCase();
    const contentId = getGmailPartHeader(node, "content-id");
    const isAttachment =
      disposition.startsWith("attachment") ||
      (Boolean(node.filename && node.filename.trim()) && !disposition.startsWith("inline"));

    if (contentId && mime.startsWith("image/")) {
      inlineCidCount += 1;
    }

    if (mime === "text/html" && node.body?.data) {
      if (isAttachment) {
        skippedHtmlAttachments += 1;
        return;
      }
      if (!html) {
        const charset = parseCharsetFromContentType(getGmailPartHeader(node, "content-type"));
        html = decodeCharsetBytes(base64UrlToBytes(node.body.data), charset);
      }
      return;
    }

    if (mime === "text/plain" && node.body?.data) {
      if (isAttachment) return;
      if (!plain) {
        const charset = parseCharsetFromContentType(getGmailPartHeader(node, "content-type"));
        plain = decodeCharsetBytes(base64UrlToBytes(node.body.data), charset);
      }
      return;
    }

    if (Array.isArray(node.parts)) {
      for (const child of node.parts) {
        walk(child, depth + 1);
      }
    }
  };

  walk(part, 0);
  return { html, plain, inlineCidCount, skippedHtmlAttachments };
}

// ============================================================================
// 3. Newsletter HTML Sanitization, Layout-vs-Data Table Classification & Chrome Filtering
// ============================================================================

const NEWSLETTER_HIDDEN_CLASS_ID_RE =
  /(?:^|[\s_-])(preheader|preview[-_]?text|mcnpreviewtext|email[-_]?preheader|email[-_]?footer|newsletter[-_]?footer|post[-_]?footer|subscription[-_]?footer|substack[-_]?footer|beehiiv[-_]?footer|view[-_]?in[-_]?browser|social[-_]?(?:bar|links|buttons|icons)|share[-_]?(?:bar|buttons|links)|app[-_]?banner)(?:$|[\s_-])/i;

const NEWSLETTER_TRACKING_IMAGE_URL_RE =
  /(?:(?:^|\/)(?:pixel|spacer|blank|1x1|beacon)\.(?:gif|png|jpe?g|webp)(?:[?#]|$)|\/1x1\/|\/(?:tracking|pixel)\/|open[-_]?pixel|\/open(?:[?#]|$)|\/track\/(?:open|click|pixel)|\/wf\/open(?:[/?#]|$)|\/tr(?:\?|$)|eotrx\.substackcdn\.com\/open|substack\.com\/api\/v1\/email\/open|list-manage\.com\/track|mailchimp\.com\/track|sendgrid\.net\/wf\/open|beehiiv\.com\/o\/|customeriomail\.com\/e\/o\/|doubleclick\.net|google-analytics\.com|facebook\.com\/tr|\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|\/avatar\/|\/avatars\/|gravatar\.com\/avatar|social[-_]?icon|twitter[-_]?icon|facebook[-_]?icon|instagram[-_]?icon|linkedin[-_]?icon|youtube[-_]?icon|unsubscribe[-_]?icon)/i;

const NEWSLETTER_NOISE_IMAGE_ATTR_RE =
  /(?:tracking|open\s*pixel|spacer|1x1|social[-_]?icon|avatar|profile[-_]?pic|brand[-_]?badge|heart[-_]?icon|comment[-_]?icon|restack[-_]?icon|share[-_]?icon)/i;

const NEWSLETTER_CHROME_PARAGRAPH_PATTERNS: RegExp[] = [
  /^(?:view|read|open)\s+(?:this\s+email\s+)?(?:in\s+(?:your\s+)?browser|online|in\s+(?:the\s+)?app)\.?$/i,
  /^(?:forward(?:ed)?\s+this\s+email\??\s*(?:subscribe\s+here)?|forward\s+to\s+a\s+friend|share\s+this\s+post|like|comment|restack|share|subscribe|upgrade\s+to\s+paid|start\s+writing|get\s+the\s+app)\.?$/i,
  /^(?:unsubscribe|manage\s+(?:your\s+)?(?:subscription|preferences)|update\s+(?:your\s+)?preferences|email\s+preferences|opt\s+out)(?:\s*[|·•-].*)?$/i,
  /(?:you(?:'re|\s+are)?\s+(?:receiving|getting)\s+this\s+email\s+because|you\s+received\s+this\s+email\s+because|you're\s+on\s+the\s+free\s+list\s+for|to\s+stop\s+receiving\s+these\s+emails|click\s+here\s+to\s+unsubscribe|unsubscribe\s+from\s+this\s+list|unsubscribe\s+at\s+any\s+time)/i,
  /(?:sent\s+via\s+substack|powered\s+by\s+(?:beehiiv|ghost|convertkit|kit|mailchimp|buttondown)|©\s*20\d{2}\b.*(?:unsubscribe|all\s+rights\s+reserved|street|ave\b|blvd\b|san\s+francisco|new\s+york))/i,
];

const CONFIRMATION_ACTION_RE =
  /\b(?:confirm\s+(?:your\s+)?(?:subscription|email|address|account)|verify\s+(?:your\s+)?(?:email|subscription|address)|activate\s+(?:your\s+)?subscription|yes,\s*subscribe\s+me)\b/i;

const UNSAFE_DROP_TAGS = new Set([
  "script",
  "style",
  "noscript",
  "template",
  "svg",
  "canvas",
  "iframe",
  "object",
  "embed",
  "applet",
  "form",
  "input",
  "select",
  "textarea",
  "button",
  "head",
  "meta",
  "link",
  "base",
  "title",
]);

function cleanNewsletterText(raw: string): string {
  let text = raw
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200f\u034f\u00ad\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  return text.trim();
}

function isNoiseNewsletterParagraph(text: string): boolean {
  const cleaned = text.trim();
  if (!cleaned) return true;
  if (/^[\s\-_=•·|~*]+$/.test(cleaned)) return true;
  // Never drop explicit subscription confirmation / verification action text
  if (CONFIRMATION_ACTION_RE.test(cleaned)) return false;
  if (cleaned.length <= 280) {
    for (const pattern of NEWSLETTER_CHROME_PARAGRAPH_PATTERNS) {
      if (pattern.test(cleaned)) return true;
    }
    if (/\bunsubscribe\b/i.test(cleaned) && cleaned.length <= 160) {
      return true;
    }
  }
  return false;
}

function isHiddenNewsletterElement(el: Element): boolean {
  if (el.hasAttribute("hidden")) return true;
  if ((el.getAttribute("aria-hidden") || "").trim().toLowerCase() === "true") return true;

  const classAndId = `${el.getAttribute("class") || ""} ${el.getAttribute("id") || ""}`.trim();
  if (classAndId && NEWSLETTER_HIDDEN_CLASS_ID_RE.test(classAndId)) {
    // Do not hide a container that explicitly holds a subscription confirmation CTA
    const txt = (el.textContent || "").trim();
    if (!CONFIRMATION_ACTION_RE.test(txt)) {
      return true;
    }
  }

  const style = (el.getAttribute("style") || "").toLowerCase();
  if (style) {
    if (/display\s*:\s*none/.test(style)) return true;
    if (/visibility\s*:\s*hidden/.test(style)) return true;
    if (/mso-hide\s*:\s*all/.test(style)) return true;
    if (/opacity\s*:\s*0(?:\.0+)?(?:\s*;|$)/.test(style)) return true;
    if (/font-size\s*:\s*(?:0(?:px|em|rem|pt|%)?|1px)(?:\s*;|$)/.test(style)) return true;
    if (/(?:^|;)\s*(?:max-)?height\s*:\s*0(?:px)?(?:\s*;|$)/.test(style) && /overflow\s*:\s*hidden/.test(style)) {
      return true;
    }
  }
  return false;
}

function parsePixelDimension(raw: string | null | undefined): number | null {
  if (!raw) return null;
  const match = /^\s*(\d+(?:\.\d+)?)\s*(?:px)?\s*$/i.exec(raw);
  if (!match) return null;
  const num = Number.parseFloat(match[1]);
  return Number.isFinite(num) ? num : null;
}

function extractInlineStyleDim(style: string, prop: "width" | "height"): number | null {
  const re = new RegExp(`(?:^|;)\\s*${prop}\\s*:\\s*(\\d+(?:\\.\\d+)?)\\s*px`, "i");
  const m = re.exec(style);
  if (!m) return null;
  const val = Number.parseFloat(m[1]);
  return Number.isFinite(val) ? val : null;
}

function resolveEditorialNewsletterImage(img: Element): { url: string; caption: string } | null {
  const rawSrc = (img.getAttribute("src") || img.getAttribute("data-src") || "").trim();
  if (!rawSrc || rawSrc.startsWith("data:") || rawSrc.startsWith("cid:") || rawSrc.startsWith("blob:")) {
    return null;
  }

  const normalizedUrl = isSafeLinkHref(rawSrc);
  if (!normalizedUrl || normalizedUrl.startsWith("mailto:")) return null;

  if (NEWSLETTER_TRACKING_IMAGE_URL_RE.test(normalizedUrl)) {
    return null;
  }

  const style = img.getAttribute("style") || "";
  const width = parsePixelDimension(img.getAttribute("width")) ?? extractInlineStyleDim(style, "width");
  const height = parsePixelDimension(img.getAttribute("height")) ?? extractInlineStyleDim(style, "height");
  if ((width !== null && width <= 2) || (height !== null && height <= 2)) {
    return null;
  }
  if (width !== null && height !== null && width <= 40 && height <= 40) {
    return null;
  }

  const attrSummary = `${img.getAttribute("alt") || ""} ${img.getAttribute("class") || ""} ${img.getAttribute("id") || ""}`.trim();
  if (attrSummary && NEWSLETTER_NOISE_IMAGE_ATTR_RE.test(attrSummary)) {
    return null;
  }

  const rawAlt = cleanNewsletterText(img.getAttribute("alt") || "");
  const caption = rawAlt.length <= 240 ? rawAlt : "";
  return { url: normalizedUrl, caption };
}

function normalizedImageDedupKey(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    return `${u.hostname.toLowerCase().replace(/^www\./, "")}${u.pathname.replace(/\/+$/, "")}`;
  } catch {
    return urlStr.trim().toLowerCase();
  }
}

/**
 * Signal-driven classification of email `<table>` elements:
 * - Returns `true` for genuine tabular data tables (metrics, financial reports, comparisons).
 * - Returns `false` for email layout wrapper tables (`role="presentation"`, single-column wrappers,
 *   nested table shells).
 */
export function isSemanticDataTable(table: Element): boolean {
  const role = (table.getAttribute("role") || "").trim().toLowerCase();
  if (role === "presentation" || role === "none") return false;

  // Tables wrapping other tables are email layout shells
  if (table.querySelector("table")) return false;

  const directRows = Array.from(table.querySelectorAll("tr"));
  if (directRows.length < 2) return false;

  const hasTheadOrTh = Boolean(table.querySelector("thead, th"));
  let maxCols = 0;
  let multiColRows = 0;
  let totalCells = 0;
  let longNarrativeCells = 0;

  for (const row of directRows) {
    const cells = Array.from(row.children).filter((c) => {
      const t = c.tagName.toLowerCase();
      return t === "td" || t === "th";
    });
    if (cells.length > maxCols) maxCols = cells.length;
    if (cells.length >= 2) multiColRows += 1;
    for (const cell of cells) {
      totalCells += 1;
      const textLen = cleanNewsletterText(cell.textContent || "").length;
      if (textLen > 240) longNarrativeCells += 1;
    }
  }

  if (maxCols < 2 || multiColRows < 2) return false;
  if (hasTheadOrTh) return true;
  // Without explicit <th>, require compact tabular cells (not multi-paragraph editorial columns)
  return totalCells >= 4 && longNarrativeCells === 0;
}

const ALLOWED_SAFE_TAGS = new Set([
  "article",
  "section",
  "div",
  "p",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "blockquote",
  "pre",
  "code",
  "ul",
  "ol",
  "li",
  "dl",
  "dt",
  "dd",
  "a",
  "strong",
  "b",
  "em",
  "i",
  "del",
  "s",
  "u",
  "sub",
  "sup",
  "br",
  "hr",
  "figure",
  "figcaption",
  "img",
  "table",
  "thead",
  "tbody",
  "tfoot",
  "tr",
  "th",
  "td",
  "span",
]);

/**
 * Sanitize untrusted newsletter HTML into clean, safe, semantic HTML:
 * - Strips scripts, styles, iframes, forms, event handlers, tracking pixels, and hidden preheaders.
 * - Unwraps layout tables into semantic `<div>` containers while keeping genuine data tables intact.
 * - Preserves safe links (with original query/signature params) and editorial images.
 */
export function sanitizeNewsletterHtml(rawHtml: string): SanitizedNewsletterHtmlResult {
  const trimmed = (rawHtml || "").trim();
  if (!trimmed) {
    return {
      safeHtml: "",
      hasDataTables: false,
      linkCount: 0,
      imageCount: 0,
      strippedTrackingPixels: 0,
    };
  }

  const wrappedHtml = /<body\b/i.test(trimmed)
    ? trimmed
    : `<!DOCTYPE html><html><body>${trimmed}</body></html>`;
  const { document } = parseHTML(wrappedHtml);
  const root = document.body || document.documentElement;
  if (!root) {
    return {
      safeHtml: "",
      hasDataTables: false,
      linkCount: 0,
      imageCount: 0,
      strippedTrackingPixels: 0,
    };
  }

  let hasDataTables = false;
  let linkCount = 0;
  let imageCount = 0;
  let strippedTrackingPixels = 0;
  const seenImageKeys = new Set<string>();

  const renderNode = (node: Node): string => {
    if (node.nodeType === 3) {
      return escapeHtml(node.nodeValue || "");
    }
    if (node.nodeType !== 1) return "";

    const el = node as Element;
    const tag = el.tagName.toLowerCase();

    if (UNSAFE_DROP_TAGS.has(tag) || tag === "footer" || tag === "nav") {
      // Preserve footer only if it contains an explicit subscription confirmation CTA
      if ((tag === "footer" || tag === "nav") && CONFIRMATION_ACTION_RE.test(el.textContent || "")) {
        // fall through to render children
      } else {
        return "";
      }
    }

    if (isHiddenNewsletterElement(el)) {
      return "";
    }

    if (tag === "img") {
      const resolved = resolveEditorialNewsletterImage(el);
      if (!resolved) {
        strippedTrackingPixels += 1;
        return "";
      }
      const dedupKey = normalizedImageDedupKey(resolved.url);
      if (seenImageKeys.has(dedupKey)) return "";
      seenImageKeys.add(dedupKey);
      imageCount += 1;
      const altAttr = resolved.caption ? ` alt="${escapeHtml(resolved.caption)}"` : ' alt=""';
      return `<img src="${escapeHtml(resolved.url)}"${altAttr} />`;
    }

    if (tag === "br") return "<br />";
    if (tag === "hr") return "<hr />";

    if (tag === "a") {
      const inner = Array.from(el.childNodes).map(renderNode).join("");
      const href = isSafeLinkHref(el.getAttribute("href") || "");
      const visibleText = cleanNewsletterText(el.textContent || "");
      if (!inner.trim()) return "";
      if (!href) return inner;
      if (visibleText && isNoiseNewsletterParagraph(visibleText)) return "";
      linkCount += 1;
      return `<a href="${escapeHtml(href)}">${inner}</a>`;
    }

    if (tag === "table") {
      if (isSemanticDataTable(el)) {
        hasDataTables = true;
        const rows = Array.from(el.querySelectorAll("tr"));
        const headerRows: string[] = [];
        const bodyRows: string[] = [];
        rows.forEach((tr, idx) => {
          const cells = Array.from(tr.children).filter((c) => {
            const ct = c.tagName.toLowerCase();
            return ct === "th" || ct === "td";
          });
          if (cells.length === 0) return;
          const isHeaderRow =
            idx === 0 &&
            (tr.parentElement?.tagName.toLowerCase() === "thead" ||
              cells.every((c) => c.tagName.toLowerCase() === "th"));
          const cellTag = isHeaderRow ? "th" : "td";
          const renderedCells = cells
            .map((c) => `<${cellTag}>${Array.from(c.childNodes).map(renderNode).join("").trim()}</${cellTag}>`)
            .join("");
          if (isHeaderRow) {
            headerRows.push(`<tr>${renderedCells}</tr>`);
          } else {
            bodyRows.push(`<tr>${renderedCells}</tr>`);
          }
        });
        // If no explicit header row, promote first row to <thead> for clean GFM pipe table compatibility
        if (headerRows.length === 0 && bodyRows.length >= 2) {
          const promoted = bodyRows.shift()!.replace(/<(\/?)td>/g, "<$1th>");
          headerRows.push(promoted);
        }
        const thead = headerRows.length > 0 ? `<thead>${headerRows.join("")}</thead>` : "";
        const tbody = bodyRows.length > 0 ? `<tbody>${bodyRows.join("")}</tbody>` : "";
        return `<table>${thead}${tbody}</table>`;
      }

      // Unwrap layout table cells into semantic containers
      const parts: string[] = [];
      for (const child of Array.from(el.childNodes)) {
        const rendered = renderNode(child);
        if (rendered.trim()) parts.push(rendered);
      }
      return parts.length > 0 ? `<div>${parts.join("\n")}</div>` : "";
    }

    // Layout table structural descendants (when parent layout table was unwrapped)
    if (tag === "thead" || tag === "tbody" || tag === "tfoot" || tag === "tr" || tag === "td" || tag === "th") {
      const inner = Array.from(el.childNodes).map(renderNode).join("");
      if (!inner.trim()) return "";
      if (tag === "td" || tag === "th") {
        const hasMedia = /<img\b/i.test(inner);
        const hasBlockMarkup = /<(?:p|div|section|article|table|ul|ol|blockquote|h[1-6]|figure|pre)\b/i.test(inner);
        const textOnly = cleanNewsletterText(el.textContent || "");
        if (!hasMedia && !hasBlockMarkup && textOnly && isNoiseNewsletterParagraph(textOnly)) {
          return "";
        }
      }
      return `<div>${inner}</div>`;
    }

    const inner = Array.from(el.childNodes).map(renderNode).join("");
    if (!inner.trim()) return "";

    if (tag === "p" || tag === "div" || tag === "section" || tag === "article" || tag === "li") {
      const textOnly = cleanNewsletterText(el.textContent || "");
      const hasMedia = /<img\b/i.test(inner);
      if (!hasMedia && textOnly && isNoiseNewsletterParagraph(textOnly)) {
        return "";
      }
    }

    if (ALLOWED_SAFE_TAGS.has(tag)) {
      return `<${tag}>${inner}</${tag}>`;
    }

    return inner;
  };

  const safeBody = Array.from(root.childNodes)
    .map(renderNode)
    .filter((s) => s.trim().length > 0)
    .join("\n")
    .trim();

  return {
    safeHtml: safeBody ? `<article>${safeBody}</article>` : "",
    hasDataTables,
    linkCount,
    imageCount,
    strippedTrackingPixels,
  };
}

// ============================================================================
// 4. Canonical Markdown-First Conversion & Rich-Span Block Projection (ADR-0033)
// ============================================================================

const ALLOWED_NEWSLETTER_BLOCK_TYPES = new Set<NewsletterBlockType>([
  "heading",
  "paragraph",
  "blockquote",
  "list_item",
  "image",
  "code",
  "table",
  "formula",
  "divider",
]);

function mapCanonicalBlockToNewsletterRaw(block: CanonicalMarkdownBlock): RawBlockWithSpans {
  const mappedType: NewsletterBlockType = ALLOWED_NEWSLETTER_BLOCK_TYPES.has(
    block.block_type as NewsletterBlockType
  )
    ? (block.block_type as NewsletterBlockType)
    : "paragraph";
  return {
    block_type: mappedType,
    level: block.level,
    plain_text: block.plain_text,
    media_ref: block.media_ref,
    rich_spans: block.rich_spans.map((s) => ({
      start: s.start,
      end: s.end,
      kind: s.kind,
      href: s.href,
    })),
  };
}

interface RawBlockWithSpans {
  block_type: NewsletterBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans: NewsletterRichSpan[];
}

/**
 * Walk inline DOM nodes and produce BOTH clean `plain_text` AND UTF-16 `rich_spans`
 * (`link` with real `href`, `bold`, `italic`, `code`, `strike`) so anchor text stays short
 * and readable while links remain clickable with full destination URLs.
 */
function collectInlineTextAndSpans(container: Element): { text: string; spans: NewsletterRichSpan[] } {
  let out = "";
  const spans: NewsletterRichSpan[] = [];

  const appendText = (raw: string): void => {
    const cleaned = raw.replace(/\u00a0/g, " ").replace(/[\u200b-\u200f\u034f\u00ad\ufeff]/g, "");
    if (!cleaned) return;
    if (out && !/\s$/.test(out) && !/^\s/.test(cleaned) && !/^[,.;:!?)]/.test(cleaned)) {
      const lastChar = out[out.length - 1];
      const firstChar = cleaned[0];
      if (/[A-Za-z0-9]/.test(lastChar) && /[A-Za-z0-9]/.test(firstChar)) {
        out += " ";
      }
    }
    out += cleaned;
  };

  const visit = (node: Node): void => {
    if (node.nodeType === 3) {
      appendText(node.nodeValue || "");
      return;
    }
    if (node.nodeType !== 1) return;
    const el = node as Element;
    const tag = el.tagName.toLowerCase();
    if (tag === "br") {
      appendText("\n");
      return;
    }
    if (tag === "img") return;

    let kind: NewsletterRichSpanKind | null = null;
    let href: string | null = null;
    if (tag === "a") {
      const safeHref = isSafeLinkHref(el.getAttribute("href") || "");
      if (safeHref) {
        kind = "link";
        href = safeHref;
      }
    } else if (tag === "strong" || tag === "b") {
      kind = "bold";
    } else if (tag === "em" || tag === "i") {
      kind = "italic";
    } else if (tag === "code") {
      kind = "code";
    } else if (tag === "del" || tag === "s") {
      kind = "strike";
    }

    const start = out.length;
    for (const child of Array.from(el.childNodes)) {
      visit(child);
    }
    const end = out.length;

    if (kind && end > start) {
      spans.push({ start, end, kind, href });
    }
  };

  for (const child of Array.from(container.childNodes)) {
    visit(child);
  }

  // Collapse runs of whitespace while keeping span offsets accurate via simple normalization
  const leadingMatch = /^\s+/.exec(out);
  const leadLen = leadingMatch ? leadingMatch[0].length : 0;
  const trimmed = out.trim();
  if (!trimmed) return { text: "", spans: [] };

  // Build index map for whitespace collapse
  let normalized = "";
  const oldToNew = new Array<number>(out.length + 1).fill(0);
  let inSpace = false;
  for (let i = 0; i < out.length; i += 1) {
    oldToNew[i] = normalized.length;
    if (i < leadLen) continue;
    const ch = out[i];
    if (/\s/.test(ch)) {
      if (!inSpace && normalized.length > 0) {
        normalized += " ";
        inSpace = true;
      }
    } else {
      normalized += ch;
      inSpace = false;
    }
  }
  normalized = normalized.trimEnd();
  oldToNew[out.length] = normalized.length;

  const adjustedSpans: NewsletterRichSpan[] = [];
  for (const s of spans) {
    const ns = Math.min(oldToNew[s.start] ?? 0, normalized.length);
    const ne = Math.min(oldToNew[s.end] ?? normalized.length, normalized.length);
    if (ne > ns) {
      adjustedSpans.push({ start: ns, end: ne, kind: s.kind, href: s.href });
    }
  }

  return { text: normalized, spans: adjustedSpans };
}

function projectSafeHtmlToRawBlocks(safeHtml: string): RawBlockWithSpans[] {
  if (!safeHtml.trim()) return [];
  const { document } = parseHTML(`<!DOCTYPE html><html><body>${safeHtml}</body></html>`);
  const root = document.body;
  if (!root) return [];

  const blocks: RawBlockWithSpans[] = [];
  const BLOCK_TAGS = new Set([
    "article",
    "section",
    "div",
    "p",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "blockquote",
    "pre",
    "ul",
    "ol",
    "li",
    "figure",
    "table",
    "hr",
    "dl",
    "dt",
    "dd",
  ]);

  const hasBlockChild = (el: Element): boolean => {
    for (const child of Array.from(el.children)) {
      const t = child.tagName.toLowerCase();
      if (BLOCK_TAGS.has(t) || t === "img") return true;
      if (hasBlockChild(child)) return true;
    }
    return false;
  };

  const pushUniqueTextBlock = (
    blockType: "paragraph" | "blockquote" | "list_item",
    text: string,
    spans: NewsletterRichSpan[]
  ): void => {
    const cleaned = text.trim();
    if (!cleaned || isNoiseNewsletterParagraph(cleaned)) return;
    const prev = blocks[blocks.length - 1];
    if (prev && prev.block_type === blockType && prev.plain_text === cleaned) return;
    blocks.push({
      block_type: blockType,
      level: null,
      plain_text: cleaned,
      media_ref: null,
      rich_spans: spans,
    });
  };

  const walk = (node: Node): void => {
    if (node.nodeType === 3) {
      const txt = cleanNewsletterText(node.nodeValue || "");
      if (txt && txt.length >= 2 && !isNoiseNewsletterParagraph(txt)) {
        pushUniqueTextBlock("paragraph", txt, []);
      }
      return;
    }
    if (node.nodeType !== 1) return;
    const el = node as Element;
    const tag = el.tagName.toLowerCase();

    if (/^h[1-6]$/.test(tag)) {
      const level = Math.min(Math.max(Number.parseInt(tag[1], 10) || 2, 1), 6);
      const { text, spans } = collectInlineTextAndSpans(el);
      if (text && !isNoiseNewsletterParagraph(text)) {
        blocks.push({ block_type: "heading", level, plain_text: text, media_ref: null, rich_spans: spans });
      }
      return;
    }

    if (tag === "hr") {
      if (blocks.length > 0 && blocks[blocks.length - 1].block_type !== "divider") {
        blocks.push({ block_type: "divider", level: null, plain_text: "", media_ref: null, rich_spans: [] });
      }
      return;
    }

    if (tag === "pre") {
      const codeEl = el.querySelector("code") || el;
      const codeText = (codeEl.textContent || "").replace(/\r\n/g, "\n").trim();
      if (codeText) {
        blocks.push({ block_type: "code", level: null, plain_text: codeText, media_ref: null, rich_spans: [] });
      }
      return;
    }

    if (tag === "img") {
      const src = (el.getAttribute("src") || "").trim();
      if (src) {
        const alt = cleanNewsletterText(el.getAttribute("alt") || "");
        blocks.push({
          block_type: "image",
          level: null,
          plain_text: alt.slice(0, 240),
          media_ref: src,
          rich_spans: [],
        });
      }
      return;
    }

    if (tag === "figure") {
      const imgs = Array.from(el.querySelectorAll("img"));
      const figcaption = el.querySelector("figcaption");
      const caption = figcaption ? cleanNewsletterText(figcaption.textContent || "") : "";
      if (imgs.length > 0) {
        imgs.forEach((img, idx) => {
          const src = (img.getAttribute("src") || "").trim();
          if (src) {
            blocks.push({
              block_type: "image",
              level: null,
              plain_text: idx === imgs.length - 1 && caption ? caption.slice(0, 240) : cleanNewsletterText(img.getAttribute("alt") || "").slice(0, 240),
              media_ref: src,
              rich_spans: [],
            });
          }
        });
        return;
      }
    }

    if (tag === "table") {
      const rows = Array.from(el.querySelectorAll("tr"));
      const rowLines: string[] = [];
      const tableSpans: NewsletterRichSpan[] = [];
      let cursor = 0;

      for (const row of rows) {
        const cells = Array.from(row.children).filter((c) => {
          const ct = c.tagName.toLowerCase();
          return ct === "th" || ct === "td";
        });
        if (cells.length === 0) continue;
        if (rowLines.length > 0) cursor += 1; // "\n"
        const cellTexts: string[] = [];
        for (let ci = 0; ci < cells.length; ci += 1) {
          if (ci > 0) cursor += 3; // " | "
          const { text, spans } = collectInlineTextAndSpans(cells[ci]);
          for (const s of spans) {
            tableSpans.push({
              start: cursor + s.start,
              end: cursor + s.end,
              kind: s.kind,
              href: s.href,
            });
          }
          cellTexts.push(text);
          cursor += text.length;
        }
        rowLines.push(cellTexts.join(" | "));
      }

      const tablePlain = rowLines.join("\n").trim();
      if (tablePlain) {
        blocks.push({
          block_type: "table",
          level: null,
          plain_text: tablePlain,
          media_ref: null,
          rich_spans: tableSpans,
        });
      }
      return;
    }

    if (tag === "blockquote") {
      if (!hasBlockChild(el)) {
        const { text, spans } = collectInlineTextAndSpans(el);
        pushUniqueTextBlock("blockquote", text, spans);
        return;
      }
      const before = blocks.length;
      for (const child of Array.from(el.childNodes)) walk(child);
      for (let i = before; i < blocks.length; i += 1) {
        if (blocks[i].block_type === "paragraph") blocks[i].block_type = "blockquote";
      }
      return;
    }

    if (tag === "ul" || tag === "ol") {
      for (const child of Array.from(el.children)) {
        if (child.tagName.toLowerCase() !== "li") continue;
        if (!hasBlockChild(child)) {
          const { text, spans } = collectInlineTextAndSpans(child);
          pushUniqueTextBlock("list_item", text, spans);
        } else {
          const before = blocks.length;
          for (const grand of Array.from(child.childNodes)) walk(grand);
          for (let i = before; i < blocks.length; i += 1) {
            if (blocks[i].block_type === "paragraph") blocks[i].block_type = "list_item";
          }
        }
      }
      return;
    }

    if (tag === "p" || !hasBlockChild(el)) {
      const { text, spans } = collectInlineTextAndSpans(el);
      pushUniqueTextBlock("paragraph", text, spans);
      return;
    }

    for (const child of Array.from(el.childNodes)) {
      walk(child);
    }
  };

  for (const child of Array.from(root.childNodes)) {
    walk(child);
  }

  return blocks;
}

/**
 * Parse plain-text-only emails into clean blocks & Markdown WITHOUT letting raw long
 * tracking URLs pollute visible body prose or reading-time calculations.
 */
function parsePlainTextNewsletterFallback(plainText: string): {
  blocks: RawBlockWithSpans[];
  markdown: string;
} {
  const normalized = plainText.replace(/\r\n/g, "\n").replace(/\r/g, "\n").trim();
  if (!normalized) return { blocks: [], markdown: "" };

  // Convert "Label (https://...)" or "Label <https://...>" into clean anchor + rich span
  const extractLineLinks = (line: string): { text: string; md: string; spans: NewsletterRichSpan[] } => {
    const spans: NewsletterRichSpan[] = [];
    let visible = "";
    let md = "";
    // Match "Anchor text (https://...)" or "<https://...>" or bare "https://..."
    const tokenRe = /([^\n()<>[\]]{2,80}?)\s*[(\[<](https?:\/\/[^\s)>\]"']+)[)\]>]|<(https?:\/\/[^\s>]+)>|(https?:\/\/[^\s)>\]"']+)/g;
    let lastIndex = 0;
    let match: RegExpExecArray | null;

    while ((match = tokenRe.exec(line)) !== null) {
      const prefix = line.slice(lastIndex, match.index);
      visible += prefix;
      md += prefix;

      if (match[1] && match[2]) {
        const label = match[1].trim();
        const safeHref = isSafeLinkHref(match[2]);
        if (safeHref) {
          const start = visible.length;
          visible += label;
          spans.push({ start, end: visible.length, kind: "link", href: safeHref });
          md += `[${label}](${safeHref})`;
        } else {
          visible += label;
          md += label;
        }
      } else {
        const rawUrl = match[3] || match[4] || "";
        const safeHref = isSafeLinkHref(rawUrl);
        if (safeHref) {
          let shortLabel = rawUrl;
          try {
            shortLabel = new URL(safeHref).hostname.replace(/^www\./, "");
          } catch {
            shortLabel = "link";
          }
          const start = visible.length;
          visible += shortLabel;
          spans.push({ start, end: visible.length, kind: "link", href: safeHref });
          md += `[${shortLabel}](${safeHref})`;
        }
      }
      lastIndex = tokenRe.lastIndex;
    }

    const tail = line.slice(lastIndex);
    visible += tail;
    md += tail;

    return { text: cleanNewsletterText(visible), md: md.trim(), spans };
  };

  let chunks = normalized
    .split(/\n{2,}/)
    .map((c) => c.trim())
    .filter(Boolean);
  if (chunks.length <= 1) {
    const singleLines = normalized
      .split(/\n/)
      .map((c) => c.trim())
      .filter(Boolean);
    if (singleLines.length > 1) chunks = singleLines;
  }

  const blocks: RawBlockWithSpans[] = [];
  const mdChunks: string[] = [];

  for (const chunk of chunks) {
    if (chunk.startsWith(">")) {
      const rawQuote = chunk.replace(/^>\s*/gm, "").replace(/\n+/g, " ");
      const { text, md, spans } = extractLineLinks(rawQuote);
      if (text && !isNoiseNewsletterParagraph(text)) {
        blocks.push({ block_type: "blockquote", level: null, plain_text: text, media_ref: null, rich_spans: spans });
        mdChunks.push(`> ${md}`);
      }
      continue;
    }
    if (/^(?:[-*•])\s+/.test(chunk)) {
      const lines = chunk.split(/\n/).map((l) => l.trim()).filter(Boolean);
      const mdList: string[] = [];
      for (const line of lines) {
        const { text, md, spans } = extractLineLinks(line.replace(/^(?:[-*•])\s+/, ""));
        if (text && !isNoiseNewsletterParagraph(text)) {
          blocks.push({ block_type: "list_item", level: null, plain_text: text, media_ref: null, rich_spans: spans });
          mdList.push(`- ${md}`);
        }
      }
      if (mdList.length > 0) mdChunks.push(mdList.join("\n"));
      continue;
    }
    const { text, md, spans } = extractLineLinks(chunk.replace(/\n+/g, " "));
    if (text && !isNoiseNewsletterParagraph(text)) {
      blocks.push({ block_type: "paragraph", level: null, plain_text: text, media_ref: null, rich_spans: spans });
      mdChunks.push(md);
    }
  }

  return { blocks, markdown: mdChunks.join("\n\n").trim() };
}

/**
 * Count visible body words strictly excluding URL strings, tracking parameters,
 * image alt captions, and dividers.
 */
export function countVisibleNewsletterWords(
  blocks: Array<{ block_type: string; plain_text: string }>,
  fallbackPlain: string = ""
): number {
  const countInString = (raw: string): number => {
    const withoutUrls = raw.replace(/https?:\/\/\S+/gi, " ");
    const cjkCount = (withoutUrls.match(CJK_GLOBAL_RE) || []).length;
    const nonCjk = withoutUrls.replace(CJK_GLOBAL_RE, " ");
    const latinWords = nonCjk
      .trim()
      .split(/\s+/)
      .filter((tok) => tok.length > 0 && /[A-Za-z0-9]/.test(tok)).length;
    return latinWords + Math.ceil(cjkCount / 2);
  };

  let effectiveWords = 0;
  for (const b of blocks) {
    if (b.block_type === "image" || b.block_type === "divider") continue;
    effectiveWords += countInString(b.plain_text);
  }
  if (effectiveWords === 0 && fallbackPlain.trim()) {
    effectiveWords = countInString(fallbackPlain);
  }
  return effectiveWords;
}

async function computeNewsletterBlockLocator(position: number, plainText: string): Promise<string> {
  const normalized = plainText.trim().split(/\s+/).filter(Boolean).join(" ");
  const digest = await sha256Hex(normalized);
  return `blk_v1_${String(position).padStart(4, "0")}_${digest.slice(0, 8)}`;
}

/**
 * Unified canonical newsletter normalization pipeline used by BOTH Gmail OAuth sync
 * and Cloudflare Email Routing inbound forwarding.
 */
export async function normalizeNewsletterDocument(params: {
  id: string;
  threadId: string | null;
  title: string;
  senderName: string;
  senderEmail: string;
  listId: string | null;
  receivedAt: string;
  snippetHint?: string;
  html: string;
  plain: string;
  source: "gmail" | "forwarding";
  malformedMime?: boolean;
  mimeFallbackReason?: string | null;
}): Promise<NormalizedNewsletterDocument> {
  const stripBoundaryDividerMarkdown = (md: string): string => {
    const dividerLineRe = /^\s*(?:---+|\*\*\*+|___+)\s*$/;
    const lines = md.replace(/\r\n/g, "\n").split("\n");
    let start = 0;
    let end = lines.length;
    while (start < end && (!lines[start].trim() || dividerLineRe.test(lines[start]))) start += 1;
    while (end > start && (!lines[end - 1].trim() || dividerLineRe.test(lines[end - 1]))) end -= 1;
    return lines.slice(start, end).join("\n").trim();
  };

  const sanitized = sanitizeNewsletterHtml(params.html || "");
  let rawBlocks: RawBlockWithSpans[] = [];
  let markdownBody = "";
  if (sanitized.safeHtml) {
    // Unified ADR-0033 / Content G converter: single canonical HTML -> Markdown -> AST path
    // so `markdown_body` and `blocks[]` achieve 100% locator & media round-trip parity.
    const canonicalDoc = htmlToCanonicalMarkdown(
      sanitized.safeHtml,
      "https://newsletter.readerpod.invalid/",
      { preserveLeadingH1: true }
    );
    markdownBody = stripBoundaryDividerMarkdown(canonicalDoc.markdown_body);
    const trimmedDoc =
      markdownBody !== canonicalDoc.markdown_body
        ? parseMarkdownToCanonicalDocument(markdownBody, null, {
            baseUrl: "https://newsletter.readerpod.invalid/",
          })
        : canonicalDoc;
    rawBlocks = trimmedDoc.blocks.map(mapCanonicalBlockToNewsletterRaw);
    if (rawBlocks.length === 0) {
      rawBlocks = projectSafeHtmlToRawBlocks(sanitized.safeHtml);
      if (rawBlocks.length > 0 && !markdownBody) {
        markdownBody = convertLegacyBlocksToMarkdown(rawBlocks).markdown_body;
      }
    }
  }

  let qualityStatus: NewsletterQualityStatus = "ready";
  let fallbackReason: string | null = params.mimeFallbackReason ?? null;

  const hasNonImageHtmlBlocks = rawBlocks.some((b) => b.block_type !== "image" && b.block_type !== "divider");
  if (!hasNonImageHtmlBlocks && (params.plain || "").trim()) {
    const plainFallback = parsePlainTextNewsletterFallback(params.plain);
    if (plainFallback.blocks.length > 0) {
      const existingImageMd = rawBlocks
        .filter((b) => b.block_type === "image" && b.media_ref)
        .map((b) => `![${(b.plain_text || "").replace(/[\r\n]+/g, " ").trim()}](${b.media_ref})`)
        .join("\n\n");
      rawBlocks = [...rawBlocks, ...plainFallback.blocks];
      markdownBody = [existingImageMd, plainFallback.markdown].filter(Boolean).join("\n\n").trim();
      qualityStatus = params.malformedMime ? "malformed_mime" : "degraded_plain_only";
      fallbackReason = fallbackReason || (params.html.trim() ? "html_yielded_no_readable_blocks" : "plain_only_email");
    }
  }

  while (rawBlocks.length > 0 && rawBlocks[0].block_type === "divider") rawBlocks.shift();
  while (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type === "divider") rawBlocks.pop();

  if (params.malformedMime) {
    qualityStatus = "malformed_mime";
    fallbackReason = fallbackReason || "malformed_mime";
  } else if (rawBlocks.length === 0) {
    qualityStatus = "degraded_empty";
    fallbackReason = fallbackReason || "no_readable_body";
  }

  const finalBlocks: NewsletterContentBlock[] = [];
  let totalLinks = sanitized.linkCount;
  for (let i = 0; i < rawBlocks.length; i += 1) {
    const raw = rawBlocks[i];
    const hashInput = raw.plain_text || raw.media_ref || raw.block_type;
    const locatorId = await computeNewsletterBlockLocator(i, hashInput);
    const block: NewsletterContentBlock = {
      locator_id: locatorId,
      position: i,
      block_type: raw.block_type,
      level: raw.level,
      plain_text: raw.plain_text,
      media_ref: raw.media_ref,
    };
    if (raw.rich_spans.length > 0) {
      block.rich_spans = raw.rich_spans;
    }
    finalBlocks.push(block);
  }

  if (totalLinks === 0) {
    totalLinks = finalBlocks.reduce(
      (sum, b) => sum + (b.rich_spans || []).filter((s) => s.kind === "link").length,
      0
    );
  }

  const blockPlainText = finalBlocks
    .filter((b) => b.block_type !== "image" && b.block_type !== "divider" && b.plain_text)
    .map((b) => b.plain_text)
    .join("\n\n");

  const resolvedPlain = blockPlainText || (params.plain || "").trim() || (params.snippetHint || "").trim();
  const safeOriginalHtml =
    sanitized.safeHtml ||
    (resolvedPlain
      ? `<article><p>${escapeHtml(resolvedPlain).replace(/\n{2,}/g, "</p><p>")}</p></article>`
      : "");

  if (!markdownBody && blockPlainText) {
    markdownBody = blockPlainText;
  }

  const contentSha256 = await sha256Hex(markdownBody || resolvedPlain || params.title);
  const heroImageUrl = finalBlocks.find((b) => b.block_type === "image" && b.media_ref)?.media_ref ?? null;
  const wordCount = countVisibleNewsletterWords(finalBlocks, resolvedPlain);
  const estimatedReadMinutes = wordCount > 0 ? Math.max(1, Math.ceil(wordCount / 225)) : 1;

  const snippetSource =
    finalBlocks.find((b) => b.block_type === "paragraph" && b.plain_text)?.plain_text ||
    (params.snippetHint || "").trim() ||
    resolvedPlain;
  const snippet = snippetSource.replace(/\s+/g, " ").trim().slice(0, 240);

  return {
    id: params.id,
    thread_id: params.threadId,
    title: params.title,
    sender_name: params.senderName,
    sender_email: params.senderEmail,
    list_id: params.listId,
    received_at: params.receivedAt,
    snippet,
    html_content: safeOriginalHtml,
    original_html_safe: safeOriginalHtml,
    plain_text: resolvedPlain,
    markdown_body: markdownBody,
    content_format: NEWSLETTER_CONTENT_FORMAT,
    content_sha256: contentSha256,
    parser_version: NEWSLETTER_PARSER_VERSION,
    quality_status: qualityStatus,
    fallback_reason: fallbackReason,
    visibility_zone: "private",
    has_data_tables: sanitized.hasDataTables,
    link_count: totalLinks,
    blocks: finalBlocks,
    hero_image_url: heroImageUrl,
    word_count: wordCount,
    estimated_read_minutes: estimatedReadMinutes,
    source: params.source,
  };
}

// ============================================================================
// 5. Historical Repair Eligibility Classifier (#38 <-> #34 Handoff Contract)
// ============================================================================

/**
 * Deterministically classifies whether a historical newsletter record requires repair
 * during #34's Markdown-first migration. Never guesses by block count and never
 * fabricates links/tables from plain text when original HTML is unavailable.
 */
export function classifyNewsletterRepairEligibility(
  record: NewsletterRepairRecordInput
): NewsletterRepairEligibility {
  const isCurrentParser = record.parser_version === NEWSLETTER_PARSER_VERSION;
  const isMarkdownV1 = record.content_format === NEWSLETTER_CONTENT_FORMAT;
  const isReady = record.quality_status === "ready";

  if (isCurrentParser && isMarkdownV1 && isReady) {
    return {
      needs_repair: false,
      action: "none",
      reason: "already_normalized_content_g_v1",
    };
  }

  if (record.has_r2_original_html) {
    return {
      needs_repair: true,
      action: "reparse_from_r2_original_html",
      reason: "private_r2_original_html_available",
    };
  }

  if (record.has_forwarding_raw_r2) {
    return {
      needs_repair: true,
      action: "reparse_from_forwarding_raw",
      reason: "private_forwarding_raw_mime_available",
    };
  }

  if (record.gmail_permission_revoked) {
    return {
      needs_repair: false,
      action: "mark_unrecoverable_revoked",
      reason: "gmail_oauth_revoked_cannot_recover_original_html",
    };
  }

  if (record.has_authorized_gmail_source) {
    return {
      needs_repair: true,
      action: "rehydrate_from_gmail_authorized",
      reason: "bounded_authorized_gmail_rehydration_available",
    };
  }

  return {
    needs_repair: false,
    action: "mark_unrecoverable_missing_source",
    reason: "no_original_html_or_authorized_source_do_not_fabricate_from_plain_text",
  };
}
