// Apify official Actor integrations & Markdown-to-ContentBlock editorial formatter
// Actors:
//   - apify/google-search-scraper (web search fallback for POST /v1/discovery/search)
//   - apify/website-content-crawler (lawful Stage 3 extraction fallback for JS-rendered / hard-to-parse pages)
//
// Strict compliance:
//   - Zero paywall bypassing, zero credential spoofing, zero mock fabrication.
//   - Fail-closed when APIFY_API_TOKEN is not configured.

import {
  computeCanonicalBlockLocator,
  normalizeImageLookupKey,
  parseMarkdownToCanonicalDocument,
  sanitizeMediaUrl,
  stripHtmlCommentsSafely,
  type MarkdownBlockType,
  type MarkdownRichSpan,
} from "./markdown-content";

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
  block_type: MarkdownBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans?: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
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
  return sanitizeMediaUrl(raw, baseUrl);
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
  text = text.replace(CJK_PAIR_SPACE_RE, "$1$2");
  text = text.replace(CJK_PAIR_SPACE_RE, "$1$2");
  return text.trim();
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

/**
 * Editorial Markdown-to-ContentBlock[] formatter delegating directly to the canonical
 * `markdown-it` AST pipeline (`markdown-content.ts`) with SHA-256 `blk_v1_*` locators.
 */
export function formatMarkdownToContentBlocks(markdown: string, baseUrl: string): ContentBlock[] {
  if (!markdown || !markdown.trim()) return [];

  const cleanedSource = stripHtmlCommentsSafely(
    markdown.replace(/\r\n/g, "\n").replace(/\r/g, "\n")
  );

  const parsed = parseMarkdownToCanonicalDocument(cleanedSource, null, {
    baseUrl,
    splitInlineImages: true,
    tightenCjkSpacing: true,
  });

  const seenImages = new Set<string>();
  const filtered: ContentBlock[] = [];

  for (const block of parsed.blocks) {
    if (block.block_type === "image" || block.block_type === "cover") {
      if (!block.media_ref || NOISE_IMAGE_URL_RE.test(block.media_ref)) continue;
      const key = normalizeImageLookupKey(block.media_ref);
      if (seenImages.has(key)) continue;
      seenImages.add(key);

      const cleanedCaption = cleanTypographyWhitespace(block.plain_text);
      const safeCaption =
        cleanedCaption && !NOISE_CAPTION_RE.test(cleanedCaption) && cleanedCaption.length <= 240
          ? cleanedCaption
          : "";
      filtered.push({
        locator_id: block.locator_id,
        position: filtered.length,
        block_type: block.block_type,
        level: null,
        plain_text: safeCaption,
        media_ref: block.media_ref,
        rich_spans: [],
      });
      continue;
    }

    if (block.block_type === "divider") {
      if (filtered.length > 0 && filtered[filtered.length - 1].block_type !== "divider") {
        filtered.push({
          locator_id: block.locator_id,
          position: filtered.length,
          block_type: "divider",
          level: null,
          plain_text: "",
          media_ref: null,
          rich_spans: [],
        });
      }
      continue;
    }

    if (block.block_type === "code" || block.block_type === "formula" || block.block_type === "table") {
      if (!block.plain_text.trim()) continue;
      filtered.push({
        locator_id: block.locator_id,
        position: filtered.length,
        block_type: block.block_type,
        level: block.level,
        plain_text: block.plain_text,
        media_ref: null,
        rich_spans: block.rich_spans,
        ...(block.media_meta ? { media_meta: block.media_meta } : {}),
      });
      continue;
    }

    if (isNoiseMarkdownText(block.plain_text)) continue;
    filtered.push({
      locator_id: block.locator_id,
      position: filtered.length,
      block_type: block.block_type,
      level: block.level,
      plain_text: block.plain_text,
      media_ref: block.media_ref,
      rich_spans: block.rich_spans,
      ...(block.media_meta ? { media_meta: block.media_meta } : {}),
    });
  }

  while (filtered.length > 0 && filtered[0].block_type === "divider") {
    filtered.shift();
  }
  while (filtered.length > 0 && filtered[filtered.length - 1].block_type === "divider") {
    filtered.pop();
  }

  return filtered.map((b, idx) => ({
    ...b,
    position: idx,
    locator_id: computeCanonicalBlockLocator(idx, b.plain_text, b.media_ref, b.block_type),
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
