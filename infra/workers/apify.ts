// Apify official Actor integrations & Markdown-to-ContentBlock editorial formatter
// Actors:
//   - apify/google-search-scraper (web search fallback for POST /v1/discovery/search)
//   - apify/website-content-crawler (lawful Stage 3 extraction fallback for JS-rendered / hard-to-parse pages)
//
// Strict compliance:
//   - Zero paywall bypassing, zero credential spoofing, zero mock fabrication.
//   - Fail-closed when APIFY_API_TOKEN is not configured.

export interface ApifyEnv {
  APIFY_API_TOKEN?: string;
}

export interface SearchResultItem {
  title: string;
  url: string;
  snippet: string;
  published_at: string | null;
  source: "exa_search" | "apify_google_search";
  blocklisted?: boolean;
}

export interface ApifyGoogleSearchOptions {
  maxResults?: number;
  languageCode?: string;
  countryCode?: string;
}

export interface ApifyCrawlerResult {
  url: string;
  title: string | null;
  description: string | null;
  author: string | null;
  published_at: string | null;
  hero_image_url: string | null;
  markdown: string | null;
  html: string | null;
}

export interface ContentBlock {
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

interface RawMarkdownBlock {
  block_type: ContentBlock["block_type"];
  level: number | null;
  plain_text: string;
  media_ref: string | null;
}

const APIFY_GOOGLE_SEARCH_TIMEOUT_MS = 20_000;
const APIFY_WEBSITE_CRAWLER_TIMEOUT_MS = 25_000;
const MAX_SEARCH_RESULTS = 10;

const CJK_CHAR_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/;
const CJK_PAIR_SPACE_RE =
  /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g;

const NOISE_IMAGE_URL_RE =
  /(\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|wx_fmt=svg|\/avatar\/|\/avatars\/|gravatar\.com\/avatar|qrcode|qr_code|\/emoji\/|\/emojis\/|pixel\.gif|spacer\.gif|blank\.gif|1x1\.|doubleclick\.net|google-analytics\.com|facebook\.com\/tr)/i;

const NOISE_CAPTION_RE =
  /(avatar|profile[-_]?pic|qrcode|qr[-_]?code|emoji|favicon|site[-_]?logo|brand[-_]?logo|badge|spacer|pixel|tracking|1x1|blank\.gif)/i;

const NOISE_LINE_PATTERNS: RegExp[] = [
  /^(share|tweet|pin|email|print|copy link|subscribe|sign up|log in|sign in|read more|continue reading)\.?$/i,
  /^(follow us on|join our newsletter|subscribe to our newsletter)/i,
  /^(长按识别二维码|扫码关注|点击上方|点击蓝字|阅读原文|往期推荐|往期回顾|更多精彩|点赞|在看|转发|分享收藏)/,
];

function resolveSafeHttpUrl(raw: string | null | undefined, baseUrl: string): string | null {
  if (!raw) return null;
  let cleaned = raw.trim().replace(/^<|>$/g, "").replace(/\\\//g, "/");
  if (
    !cleaned ||
    cleaned.startsWith("data:") ||
    cleaned.startsWith("blob:") ||
    cleaned.startsWith("javascript:") ||
    cleaned.startsWith("mailto:")
  ) {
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
    return parsed.toString();
  } catch {
    return null;
  }
}

function normalizedImageKey(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    return `${u.hostname.toLowerCase().replace(/^www\./, "")}${u.pathname.replace(/\/+$/, "")}`;
  } catch {
    return urlStr.trim().toLowerCase();
  }
}

function decodeMinimalEntities(raw: string): string {
  return raw
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, " ");
}

function cleanTypographyWhitespace(raw: string): string {
  let text = decodeMinimalEntities(raw)
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200d\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
  // Remove artificial spaces between adjacent CJK characters/punctuation (run twice for 3+ char runs)
  text = text.replace(CJK_PAIR_SPACE_RE, "$1$2");
  text = text.replace(CJK_PAIR_SPACE_RE, "$1$2");
  return text.trim();
}

function joinMarkdownLines(lines: string[]): string {
  let acc = "";
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) continue;
    if (!acc) {
      acc = line;
      continue;
    }
    const lastChar = acc[acc.length - 1];
    const firstChar = line[0];
    if (CJK_CHAR_RE.test(lastChar) && CJK_CHAR_RE.test(firstChar)) {
      acc += line;
    } else if (/[(\[【「『“‘]/.test(lastChar) || /[.,;:!?)\]】」』”’、。，；：！？]/.test(firstChar)) {
      acc += line;
    } else {
      acc += ` ${line}`;
    }
  }
  return acc;
}

function stripInlineMarkdown(raw: string): string {
  let text = raw;

  // Replace linked images [![alt](img)](link) -> alt (standalone images are handled before this)
  text = text.replace(/\[!\[([^\]]*)\]\([^)]+\)\]\([^)]+\)/g, "$1");
  // Replace inline images ![alt](url) -> alt
  text = text.replace(/!\[([^\]]*)\]\([^)]+\)/g, "$1");
  // Replace markdown links [label](url "optional title") -> label
  text = text.replace(/\[([^\]]+)\]\((?:[^()\s]+|\([^()]*\))+(?:\s+["'][^"']*["'])?\)/g, "$1");
  // Remove empty markdown links [](url)
  text = text.replace(/\[\]\([^)]*\)/g, "");
  // Replace reference-style links [label][ref] -> label
  text = text.replace(/\[([^\]]+)\]\[[^\]]*\]/g, "$1");
  // Unwrap autolinks <https://...>
  text = text.replace(/<(https?:\/\/[^>\s]+)>/g, "$1");
  // Strip inline HTML tags while keeping text inside
  text = text.replace(/<\/?(?:span|em|strong|b|i|u|a|sup|sub|small|mark|abbr|cite|time|font|div|p|br)\b[^>]*>/gi, " ");
  // Inline code `code` -> code
  text = text.replace(/`([^`]+)`/g, "$1");
  // Bold + italic ***text*** or ___text___
  text = text.replace(/\*\*\*([^*\n]+)\*\*\*/g, "$1");
  text = text.replace(/___([^_\n]+)___/g, "$1");
  // Bold **text** or __text__
  text = text.replace(/\*\*([^*\n]+)\*\*/g, "$1");
  text = text.replace(/(^|[\s(\[【「『“‘"'.,;:!?])__([^_\n]+)__(?=$|[\s)\]】」』”’"'.,;:!?])/g, "$1$2");
  // Italic *text* or _text_ (avoid stripping snake_case_identifiers)
  text = text.replace(/\*([^*\n]+)\*/g, "$1");
  text = text.replace(/(^|[\s(\[【「『“‘"'.,;:!?])_([^_\n]+)_(?=$|[\s)\]】」』”’"'.,;:!?])/g, "$1$2");
  // Strikethrough ~~text~~
  text = text.replace(/~~([^~\n]+)~~/g, "$1");
  // Unescape markdown punctuation escapes (\*, \_, \#, \[, \], \(, \), \\, \-)
  text = text.replace(/\\([\\`*_{}[\]()#+\-.!>~|])/g, "$1");

  return cleanTypographyWhitespace(text);
}

function isNoiseMarkdownText(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed) return true;
  if (trimmed.length <= 1 && !CJK_CHAR_RE.test(trimmed)) return true;
  for (const re of NOISE_LINE_PATTERNS) {
    if (re.test(trimmed)) return true;
  }
  return false;
}

function parseIsoDateSafe(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const d = new Date(trimmed);
  if (!Number.isNaN(d.getTime()) && d.getUTCFullYear() >= 1990 && d.getUTCFullYear() <= 2100) {
    return d.toISOString();
  }
  return null;
}

function computeSyncLocator(position: number, seed: string): string {
  const normalized = seed.trim().split(/\s+/).filter(Boolean).join(" ");
  let hash = 0x811c9dc5;
  for (let i = 0; i < normalized.length; i++) {
    hash ^= normalized.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  const hex = (hash >>> 0).toString(16).padStart(8, "0");
  return `blk_v1_${String(position).padStart(4, "0")}_${hex}`;
}

/**
 * Editorial Markdown-to-ContentBlock[] formatter.
 * Converts Apify, Exa, or Firecrawl Markdown into clean, structured ReaderPod blocks
 * with normalized CJK/English typography (no raw `##`, `**`, or broken image links).
 */
export function formatMarkdownToContentBlocks(markdown: string, baseUrl: string): ContentBlock[] {
  if (!markdown || !markdown.trim()) return [];

  // Normalize line endings and remove HTML comments
  const cleanedSource = markdown
    .replace(/\r\n/g, "\n")
    .replace(/\r/g, "\n")
    .replace(/<!--[\s\S]*?-->/g, "");

  const lines = cleanedSource.split("\n");
  const rawBlocks: RawMarkdownBlock[] = [];
  const seenImages = new Set<string>();

  const emitImage = (rawUrl: string, rawCaption: string): void => {
    const resolved = resolveSafeHttpUrl(rawUrl, baseUrl);
    if (!resolved || NOISE_IMAGE_URL_RE.test(resolved)) return;
    const key = normalizedImageKey(resolved);
    if (seenImages.has(key)) return;
    seenImages.add(key);

    const cleanedCaption = stripInlineMarkdown(rawCaption);
    const safeCaption =
      cleanedCaption && !NOISE_CAPTION_RE.test(cleanedCaption) && cleanedCaption.length <= 240
        ? cleanedCaption
        : "";
    rawBlocks.push({
      block_type: "image",
      level: null,
      plain_text: safeCaption,
      media_ref: resolved,
    });
  };

  const emitDivider = (): void => {
    if (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type !== "divider") {
      rawBlocks.push({
        block_type: "divider",
        level: null,
        plain_text: "",
        media_ref: null,
      });
    }
  };

  const emitParagraphWithEmbeddedImages = (
    textLines: string[],
    blockType: "paragraph" | "blockquote" | "list_item"
  ): void => {
    const joined = joinMarkdownLines(textLines);
    if (!joined) return;

    // Extract any inline markdown images ![alt](url "title") in document order
    const imageRe = /!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+["']([^"']*)["'])?\s*\)/g;
    let lastIndex = 0;
    let match: RegExpExecArray | null;
    let foundImage = false;

    while ((match = imageRe.exec(joined)) !== null) {
      foundImage = true;
      const before = joined.slice(lastIndex, match.index);
      const cleanedBefore = stripInlineMarkdown(before);
      if (cleanedBefore && !isNoiseMarkdownText(cleanedBefore)) {
        rawBlocks.push({
          block_type: blockType,
          level: null,
          plain_text: cleanedBefore,
          media_ref: null,
        });
      }
      const alt = match[1] || match[3] || "";
      const imgUrl = match[2] || "";
      emitImage(imgUrl, alt);
      lastIndex = match.index + match[0].length;
    }

    if (foundImage) {
      const after = joined.slice(lastIndex);
      const cleanedAfter = stripInlineMarkdown(after);
      if (cleanedAfter && !isNoiseMarkdownText(cleanedAfter)) {
        rawBlocks.push({
          block_type: blockType,
          level: null,
          plain_text: cleanedAfter,
          media_ref: null,
        });
      }
      return;
    }

    const cleaned = stripInlineMarkdown(joined);
    if (cleaned && !isNoiseMarkdownText(cleaned)) {
      rawBlocks.push({
        block_type: blockType,
        level: null,
        plain_text: cleaned,
        media_ref: null,
      });
    }
  };

  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const trimmed = line.trim();

    // Blank line
    if (!trimmed) {
      i++;
      continue;
    }

    // Skip reference link definitions like: [1]: https://example.com
    if (/^\[[^\]]+\]:\s*\S+/.test(trimmed)) {
      i++;
      continue;
    }

    // Fenced code block (``` or ~~~)
    const fenceMatch = trimmed.match(/^(`{3,}|~{3,})/);
    if (fenceMatch) {
      const fenceChar = fenceMatch[1][0];
      const fenceLen = fenceMatch[1].length;
      const closeRe = new RegExp(`^${fenceChar}{${fenceLen},}\\s*$`);
      const codeLines: string[] = [];
      i++;
      while (i < lines.length && !closeRe.test(lines[i].trim())) {
        codeLines.push(lines[i]);
        i++;
      }
      if (i < lines.length) i++; // consume closing fence
      const codeText = codeLines.join("\n").trim();
      if (codeText) {
        rawBlocks.push({
          block_type: "code",
          level: null,
          plain_text: codeText,
          media_ref: null,
        });
      }
      continue;
    }

    // Horizontal rule -> divider
    if (/^(?:[-*_]\s*){3,}$/.test(trimmed)) {
      emitDivider();
      i++;
      continue;
    }

    // ATX Heading (# to ######)
    const headingMatch = trimmed.match(/^(#{1,6})\s+(.+?)\s*#*$/);
    if (headingMatch) {
      const level = headingMatch[1].length;
      const text = stripInlineMarkdown(headingMatch[2]);
      if (text && !isNoiseMarkdownText(text)) {
        rawBlocks.push({
          block_type: "heading",
          level,
          plain_text: text,
          media_ref: null,
        });
      }
      i++;
      continue;
    }

    // Standalone image or linked image: ![alt](url) or [![alt](url)](link)
    const linkedImgMatch = trimmed.match(
      /^\[!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+["']([^"']*)["'])?\s*\)\]\([^)]+\)$/
    );
    if (linkedImgMatch) {
      emitImage(linkedImgMatch[2], linkedImgMatch[1] || linkedImgMatch[3] || "");
      i++;
      continue;
    }
    const standaloneImgMatch = trimmed.match(
      /^!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+["']([^"']*)["'])?\s*\)$/
    );
    if (standaloneImgMatch) {
      emitImage(standaloneImgMatch[2], standaloneImgMatch[1] || standaloneImgMatch[3] || "");
      i++;
      continue;
    }

    // Blockquote (> ...)
    if (/^>\s?/.test(trimmed)) {
      const quoteLines: string[] = [];
      while (i < lines.length && /^>\s?/.test(lines[i].trim())) {
        const content = lines[i].trim().replace(/^>+\s?/, "");
        if (!content.trim()) {
          if (quoteLines.length > 0) {
            emitParagraphWithEmbeddedImages(quoteLines, "blockquote");
            quoteLines.length = 0;
          }
        } else {
          quoteLines.push(content);
        }
        i++;
      }
      if (quoteLines.length > 0) {
        emitParagraphWithEmbeddedImages(quoteLines, "blockquote");
      }
      continue;
    }

    // Unordered or ordered list item
    const listMatch = line.match(/^\s*(?:[-*+]|\d+[.)])\s+(.+)$/);
    if (listMatch) {
      const itemLines: string[] = [listMatch[1]];
      i++;
      // Collect indented continuation lines belonging to this list item
      while (
        i < lines.length &&
        lines[i].trim().length > 0 &&
        /^\s{2,}/.test(lines[i]) &&
        !/^\s*(?:[-*+]|\d+[.)])\s+/.test(lines[i]) &&
        !/^\s*(`{3,}|~{3,}|#{1,6}\s|>\s?)/.test(lines[i])
      ) {
        itemLines.push(lines[i].trim());
        i++;
      }
      emitParagraphWithEmbeddedImages(itemLines, "list_item");
      continue;
    }

    // Setext heading (current line followed by === or ---)
    if (i + 1 < lines.length) {
      const nextTrimmed = lines[i + 1].trim();
      if (/^={3,}$/.test(nextTrimmed) || /^-{3,}$/.test(nextTrimmed)) {
        const level = nextTrimmed[0] === "=" ? 1 : 2;
        const text = stripInlineMarkdown(trimmed);
        if (text && !isNoiseMarkdownText(text)) {
          rawBlocks.push({
            block_type: "heading",
            level,
            plain_text: text,
            media_ref: null,
          });
        }
        i += 2;
        continue;
      }
    }

    // Standard paragraph: accumulate until blank line or next block construct
    const paraLines: string[] = [];
    while (i < lines.length) {
      const cur = lines[i];
      const curTrim = cur.trim();
      if (!curTrim) break;
      if (
        paraLines.length > 0 &&
        (/^(`{3,}|~{3,})/.test(curTrim) ||
          /^(#{1,6})\s+/.test(curTrim) ||
          /^>\s?/.test(curTrim) ||
          /^(?:[-*_]\s*){3,}$/.test(curTrim) ||
          /^\s*(?:[-*+]|\d+[.)])\s+/.test(cur) ||
          /^!\[[^\]]*\]\([^)]+\)$/.test(curTrim))
      ) {
        break;
      }
      paraLines.push(curTrim);
      i++;
    }
    emitParagraphWithEmbeddedImages(paraLines, "paragraph");
  }

  // Trim leading and trailing dividers
  while (rawBlocks.length > 0 && rawBlocks[0].block_type === "divider") {
    rawBlocks.shift();
  }
  while (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type === "divider") {
    rawBlocks.pop();
  }

  return rawBlocks.map((raw, idx) => ({
    locator_id: computeSyncLocator(idx, raw.plain_text || raw.media_ref || raw.block_type),
    position: idx,
    block_type: raw.block_type,
    level: raw.level,
    plain_text: raw.plain_text,
    media_ref: raw.media_ref,
  }));
}

interface ApifyGoogleOrganicResult {
  title?: string;
  url?: string;
  description?: string;
  date?: string;
}

interface ApifyGoogleSearchPage {
  organicResults?: ApifyGoogleOrganicResult[];
}

/**
 * Calls Apify official Actor `apify/google-search-scraper` via synchronous run-dataset endpoint.
 * Fail-closed: returns [] immediately when APIFY_API_TOKEN is missing.
 */
export async function runApifyGoogleSearch(
  query: string,
  env?: ApifyEnv,
  options?: ApifyGoogleSearchOptions
): Promise<SearchResultItem[]> {
  const token = (env?.APIFY_API_TOKEN || "").trim();
  const trimmedQuery = query.trim();
  if (!token || !trimmedQuery) {
    return [];
  }

  const maxResults = Math.min(Math.max(options?.maxResults ?? MAX_SEARCH_RESULTS, 1), MAX_SEARCH_RESULTS);
  const endpoint = `https://api.apify.com/v2/acts/apify~google-search-scraper/run-sync-get-dataset-items?token=${encodeURIComponent(token)}&timeout=20`;

  const payload: Record<string, unknown> = {
    queries: trimmedQuery,
    maxPagesPerQuery: 1,
    resultsPerPage: maxResults,
    mobileResults: false,
    includeUnfilteredResults: false,
  };
  if (options?.languageCode) {
    payload.languageCode = options.languageCode;
  }
  if (options?.countryCode) {
    payload.countryCode = options.countryCode;
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), APIFY_GOOGLE_SEARCH_TIMEOUT_MS);

  try {
    const resp = await fetch(endpoint, {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify(payload),
    });

    if (!resp.ok) {
      return [];
    }

    const pages = (await resp.json()) as unknown;
    if (!Array.isArray(pages)) {
      return [];
    }

    const items: SearchResultItem[] = [];
    const seenUrls = new Set<string>();

    for (const page of pages as ApifyGoogleSearchPage[]) {
      const organic = Array.isArray(page?.organicResults) ? page.organicResults : [];
      for (const entry of organic) {
        if (items.length >= maxResults) break;
        const resolvedUrl = resolveSafeHttpUrl(entry.url, "https://www.google.com");
        if (!resolvedUrl || seenUrls.has(resolvedUrl)) continue;
        const title = cleanTypographyWhitespace(entry.title || "");
        if (!title) continue;
        seenUrls.add(resolvedUrl);

        items.push({
          title,
          url: resolvedUrl,
          snippet: cleanTypographyWhitespace(entry.description || ""),
          published_at: parseIsoDateSafe(entry.date),
          source: "apify_google_search",
        });
      }
      if (items.length >= maxResults) break;
    }

    return items;
  } catch {
    return [];
  } finally {
    clearTimeout(timer);
  }
}

interface ApifyWebsiteCrawlerItem {
  url?: string;
  crawl?: {
    loadedUrl?: string;
    httpStatusCode?: number;
  };
  metadata?: {
    title?: string;
    description?: string;
    author?: string;
    openGraph?: Array<{ property?: string; content?: string }>;
  };
  markdown?: string;
  html?: string;
  text?: string;
}

/**
 * Calls Apify official Actor `apify/website-content-crawler` via synchronous run-dataset endpoint.
 * Strictly a lawful Stage 3 fallback for legally accessible / JS-rendered / hard-to-parse pages.
 * Fail-closed: returns null immediately when APIFY_API_TOKEN is missing.
 */
export async function runApifyWebsiteCrawler(
  url: string,
  env?: ApifyEnv
): Promise<ApifyCrawlerResult | null> {
  const token = (env?.APIFY_API_TOKEN || "").trim();
  const targetUrl = url.trim();
  if (!token || !targetUrl) {
    return null;
  }

  const endpoint = `https://api.apify.com/v2/acts/apify~website-content-crawler/run-sync-get-dataset-items?token=${encodeURIComponent(token)}&timeout=25`;

  const payload = {
    startUrls: [{ url: targetUrl }],
    maxCrawlPages: 1,
    maxCrawlDepth: 0,
    saveMarkdown: true,
    saveHtml: true,
    removeCookieWarnings: true,
  };

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), APIFY_WEBSITE_CRAWLER_TIMEOUT_MS);

  try {
    const resp = await fetch(endpoint, {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify(payload),
    });

    if (!resp.ok) {
      return null;
    }

    const items = (await resp.json()) as unknown;
    if (!Array.isArray(items) || items.length === 0) {
      return null;
    }

    const first = items[0] as ApifyWebsiteCrawlerItem;
    const effectiveUrl = first.crawl?.loadedUrl || first.url || targetUrl;
    const ogList = Array.isArray(first.metadata?.openGraph) ? first.metadata.openGraph : [];
    const findOg = (prop: string): string | null => {
      const hit = ogList.find((entry) => (entry.property || "").toLowerCase() === prop);
      return hit?.content?.trim() || null;
    };

    const rawHero = findOg("og:image") || findOg("og:image:secure_url") || findOg("twitter:image");
    const heroImageUrl = resolveSafeHttpUrl(rawHero, effectiveUrl);
    const publishedAt = parseIsoDateSafe(
      findOg("article:published_time") || findOg("og:article:published_time")
    );

    const markdown =
      typeof first.markdown === "string" && first.markdown.trim()
        ? first.markdown
        : typeof first.text === "string" && first.text.trim()
          ? first.text
          : null;
    const html = typeof first.html === "string" && first.html.trim() ? first.html : null;

    if (!markdown && !html) {
      return null;
    }

    return {
      url: effectiveUrl,
      title: first.metadata?.title ? cleanTypographyWhitespace(first.metadata.title) : null,
      description: first.metadata?.description ? cleanTypographyWhitespace(first.metadata.description) : null,
      author: first.metadata?.author ? cleanTypographyWhitespace(first.metadata.author) : null,
      published_at: publishedAt,
      hero_image_url: heroImageUrl,
      markdown,
      html,
    };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}
