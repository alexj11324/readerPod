/**
 * Author Registry V2 — Layer 1: Open-Source RSSHub / RSSHub Radar / Native RSS Discovery
 *
 * Acquisition priority (ZERO hardcoded editorial publication domain lists — AGENTS.md D9):
 *   1. Open-source RSSHub (`env.RSSHUB_BASE_URL` HTTP priority, else serverless `env.RSSHUB_CONTAINER`):
 *      - Fetches & caches RSSHub Radar rules (`/api/radar/rules`) in R2 (24h TTL) so checking
 *        whether a domain matches a community adapter NEVER wakes the serverless container on
 *        unmatched domains; only wakes `RssHubContainer` when a route actually needs to be fetched
 *        (or when the 24h R2 Radar rules cache is cold).
 *      - Supports generic protocol routes (X/Twitter, GitHub, Medium, YouTube, Mastodon) ONLY
 *        when `env.RSSHUB_BASE_URL` or `env.RSSHUB_CONTAINER` is configured; skips cleanly when
 *        neither is available.
 *   2. Signal-driven native RSS 2.0 / Atom 1.0 / JSON Feed auto-discovery:
 *      - Parses `<link rel="alternate" type="application/rss+xml|atom+xml|application/feed+json">`
 *        from article HTML, author profile HTML, or personal-site homepage HTML.
 *      - Probes standard author-profile feed conventions (`<profileUrl>/rss`, `<profileUrl>/feed`,
 *        `<profileUrl>/rss.xml`, `<profileUrl>/atom.xml`, `<profileUrl>.rss`) derived strictly
 *        from discovered author profile URLs (e.g. JSON-LD `author.url`, `<a rel="author">`).
 *      - For verified personal sites ONLY, probes common site-root feed paths (`/feed`, `/rss.xml`,
 *        `/atom.xml`, `/index.xml`, etc.). NEVER probes site-root feeds for multi-author writers.
 *   3. Universal RSS 2.0 / Atom 1.0 / JSON Feed parser:
 *      - Extracts author avatar, bio, and up to 30 real articles with titles, URLs, published_at,
 *        summaries, cover_image_url, and author_name.
 */

import {
  fetchFromRssHubContainer,
  stopRssHubContainer,
  type RssHubContainerNamespace,
} from "./rsshub-container";

export interface RssHubEnv {
  RSSHUB_BASE_URL?: string;
  RSSHUB_CONTAINER?: RssHubContainerNamespace;
  RSSHUB_KEEP_WARM?: boolean;
  CONTENT_BUCKET?: R2Bucket;
}

export interface RssHubRadarRule {
  title?: string;
  docs?: string;
  source?: string[];
  target?: string;
}

export type RssHubRadarRulesMap = Record<
  string,
  Record<string, RssHubRadarRule[] | string | undefined>
>;

export interface Layer1Article {
  title: string;
  url: string;
  published_at: string | null;
  summary: string | null;
  source_name: string | null;
  cover_image_url: string | null;
  author_name?: string | null;
}

export interface ParsedFeedDocument {
  format: "rss" | "atom" | "json_feed";
  feedUrl: string;
  title: string | null;
  bio: string | null;
  avatarUrl: string | null;
  authorName: string | null;
  articles: Layer1Article[];
  distinctAuthors: string[];
}

export interface Layer1AuthorDiscoveryInput {
  domain: string;
  authorName?: string | null;
  isPersonalSite: boolean;
  articleUrl?: string | null;
  articleHtml?: string | null;
  profileUrl?: string | null;
  profileHtml?: string | null;
  homepageUrl?: string | null;
  homepageHtml?: string | null;
  handle?: string | null;
  sameAs?: string[];
  maxArticles?: number;
}

export interface Layer1AuthorDiscoveryResult {
  layer: "rsshub" | "native_rss" | "none";
  feedUrl: string | null;
  rsshubRoute: string | null;
  profileUrl: string | null;
  avatarUrl: string | null;
  bio: string | null;
  authorName: string | null;
  articles: Layer1Article[];
  distinctAuthors: string[];
}

const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const FEED_FETCH_TIMEOUT_MS = 4_000;
const PROFILE_PROBE_TIMEOUT_MS = 2_500;
const RADAR_FETCH_TIMEOUT_MS = 3_000;
const CONTAINER_FEED_FETCH_TIMEOUT_MS = 15_000;
const CONTAINER_RADAR_FETCH_TIMEOUT_MS = 12_000;
export const RADAR_CACHE_R2_KEY = "authors/rsshub-radar-rules/v1.json";
export const RSSHUB_CONTAINER_CACHE_SOURCE = "container://rsshub";
const RADAR_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_FEED_TEXT_CHARS = 550_000;
export const LAYER1_MAX_ARTICLES = 30;

export const COMMON_PERSONAL_FEED_PATHS: readonly string[] = [
  "/feed",
  "/feed/",
  "/rss",
  "/rss.xml",
  "/atom.xml",
  "/index.xml",
  "/feed.xml",
  "/blog/feed",
];

const AUTHOR_PROFILE_FEED_SUFFIXES: readonly string[] = [
  "/rss",
  "/feed",
  "/rss.xml",
  "/atom.xml",
  ".rss",
  ".xml",
];

const TRACKING_IMAGE_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|\/stat\?|\/track\?)/i;

function decodeHtmlEntities(input: string): string {
  return input
    .replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&nbsp;/gi, " ")
    .replace(/&ndash;/gi, "\u2013")
    .replace(/&mdash;/gi, "\u2014")
    .replace(/&lsquo;/gi, "\u2018")
    .replace(/&rsquo;/gi, "\u2019")
    .replace(/&ldquo;/gi, "\u201C")
    .replace(/&rdquo;/gi, "\u201D")
    .replace(/&hellip;/gi, "\u2026")
    .replace(/&#(\d+);/g, (_m, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&#x([0-9a-f]+);/gi, (_m, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    });
}

function stripCdata(raw: string): string {
  const trimmed = raw.trim();
  const cdataMatch = /^<!\[CDATA\[([\s\S]*?)\]\]>$/i.exec(trimmed);
  return cdataMatch ? cdataMatch[1] : trimmed;
}

function stripTagsAndClean(raw: string): string {
  return decodeHtmlEntities(stripCdata(raw).replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}

function cleanExcerpt(raw: string | null | undefined, maxLen = 320): string | null {
  if (!raw) return null;
  const cleaned = stripTagsAndClean(raw);
  if (cleaned.length < 4) return null;
  return cleaned.length > maxLen ? `${cleaned.slice(0, maxLen - 3).trimEnd()}...` : cleaned;
}

function resolveHttpUrl(raw: string | null | undefined, baseUrl?: string): string | null {
  if (!raw) return null;
  const cleaned = decodeHtmlEntities(stripCdata(raw)).trim();
  if (!cleaned || cleaned.startsWith("data:") || cleaned.startsWith("javascript:")) {
    return null;
  }
  try {
    const resolved = baseUrl ? new URL(cleaned, baseUrl) : new URL(cleaned);
    if (resolved.protocol !== "http:" && resolved.protocol !== "https:") {
      return null;
    }
    return resolved.toString();
  } catch {
    return null;
  }
}

function parseAttributes(tag: string): Record<string, string> {
  const attrs: Record<string, string> = {};
  const firstSpace = tag.search(/\s/);
  if (firstSpace < 0) return attrs;
  const body = tag.slice(firstSpace);
  const re =
    /([a-zA-Z_:][-a-zA-Z0-9_:.]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let match: RegExpExecArray | null;
  while ((match = re.exec(body)) !== null) {
    const key = match[1].toLowerCase();
    const val = match[2] ?? match[3] ?? match[4] ?? "";
    attrs[key] = decodeHtmlEntities(val).trim();
  }
  return attrs;
}

function normalizeIsoDate(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const cleaned = stripTagsAndClean(raw);
  if (!cleaned) return null;
  const parsed = Date.parse(cleaned);
  if (!Number.isFinite(parsed)) return null;
  return new Date(parsed).toISOString();
}

function extractFirstTagBody(xml: string, tagNames: string[]): string | null {
  for (const tag of tagNames) {
    const escaped = tag.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const re = new RegExp(`<${escaped}\\b[^>]*>([\\s\\S]*?)<\\/${escaped}>`, "i");
    const m = re.exec(xml);
    if (m?.[1] !== undefined) {
      const value = stripCdata(m[1]).trim();
      if (value) return value;
    }
  }
  return null;
}

function extractFirstImageFromHtmlSnippet(rawHtml: string, baseUrl?: string): string | null {
  const imgRegex = /<img\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = imgRegex.exec(rawHtml)) !== null) {
    const attrs = parseAttributes(match[0]);
    const src = attrs.src || attrs["data-src"] || "";
    const resolved = resolveHttpUrl(src, baseUrl);
    if (!resolved || TRACKING_IMAGE_RE.test(resolved)) continue;
    const width = Number.parseInt(attrs.width || "", 10);
    const height = Number.parseInt(attrs.height || "", 10);
    if ((Number.isFinite(width) && width <= 16) || (Number.isFinite(height) && height <= 16)) {
      continue;
    }
    return resolved;
  }
  return null;
}

function extractMediaCoverFromXmlBlock(block: string, baseUrl: string): string | null {
  // 1. <media:content url="..." medium="image|..."> or <media:thumbnail url="...">
  const mediaTagRegex = /<(?:media:content|media:thumbnail|itunes:image|enclosure)\b[^>]*>/gi;
  let m: RegExpExecArray | null;
  while ((m = mediaTagRegex.exec(block)) !== null) {
    const tag = m[0];
    const attrs = parseAttributes(tag);
    const tagLower = tag.toLowerCase();
    const candidate = attrs.url || attrs.href || "";
    if (!candidate) continue;
    if (tagLower.startsWith("<enclosure")) {
      const type = (attrs.type || "").toLowerCase();
      if (type && !type.startsWith("image/")) continue;
    }
    if (tagLower.startsWith("<media:content")) {
      const medium = (attrs.medium || "").toLowerCase();
      const type = (attrs.type || "").toLowerCase();
      if (medium && medium !== "image" && !type.startsWith("image/")) continue;
      if (!medium && type && !type.startsWith("image/")) continue;
    }
    const resolved = resolveHttpUrl(candidate, baseUrl);
    if (resolved && !TRACKING_IMAGE_RE.test(resolved)) {
      return resolved;
    }
  }

  // 2. <link rel="enclosure" type="image/..." href="...">
  const linkRegex = /<link\b[^>]*>/gi;
  while ((m = linkRegex.exec(block)) !== null) {
    const attrs = parseAttributes(m[0]);
    const rel = (attrs.rel || "").toLowerCase();
    const type = (attrs.type || "").toLowerCase();
    if (rel === "enclosure" && type.startsWith("image/") && attrs.href) {
      const resolved = resolveHttpUrl(attrs.href, baseUrl);
      if (resolved && !TRACKING_IMAGE_RE.test(resolved)) return resolved;
    }
  }

  // 3. First non-tracking <img> embedded in <content:encoded>, <content>, or <description>
  const htmlBody = extractFirstTagBody(block, ["content:encoded", "content", "description", "summary"]);
  if (htmlBody) {
    return extractFirstImageFromHtmlSnippet(decodeHtmlEntities(htmlBody), baseUrl);
  }
  return null;
}

function extractFeedChannelAvatar(channelHeaderXml: string, baseUrl: string): string | null {
  // Prefer <itunes:image href="...">, then <image><url>, then <logo>, then <icon>
  const itunesMatch = /<itunes:image\b[^>]*>/i.exec(channelHeaderXml);
  if (itunesMatch) {
    const attrs = parseAttributes(itunesMatch[0]);
    const url = resolveHttpUrl(attrs.href || attrs.url, baseUrl);
    if (url && !TRACKING_IMAGE_RE.test(url)) return url;
  }

  const imageBlock = /<image\b[^>]*>([\s\S]*?)<\/image>/i.exec(channelHeaderXml);
  if (imageBlock?.[1]) {
    const urlBody = extractFirstTagBody(imageBlock[1], ["url"]);
    const resolved = resolveHttpUrl(urlBody, baseUrl);
    if (resolved && !TRACKING_IMAGE_RE.test(resolved)) return resolved;
  }

  const logoOrIcon = extractFirstTagBody(channelHeaderXml, ["logo", "icon"]);
  if (logoOrIcon) {
    const resolved = resolveHttpUrl(logoOrIcon, baseUrl);
    if (resolved && !TRACKING_IMAGE_RE.test(resolved)) return resolved;
  }

  return null;
}

function normalizeAuthorLabel(raw: string | null | undefined): string | null {
  if (!raw) return null;
  let cleaned = stripTagsAndClean(raw);
  if (!cleaned) return null;
  // Handle RSS managingEditor/author format: "email@example.com (Jane Doe)"
  const parenMatch = /\(([^()]{2,80})\)/.exec(cleaned);
  if (cleaned.includes("@") && parenMatch?.[1]) {
    cleaned = parenMatch[1].trim();
  }
  if (!cleaned || cleaned.includes("@") || cleaned.startsWith("http") || cleaned.length > 80) {
    return null;
  }
  return cleaned;
}

export function isAuthorScopedFeedUrl(feedUrl: string, authorName?: string | null): boolean {
  const lower = feedUrl.toLowerCase();
  const slug = (authorName || "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return (
    lower.includes("/profile/") ||
    lower.includes("/profiles/") ||
    lower.includes("/author/") ||
    lower.includes("/authors/") ||
    lower.includes("/writer/") ||
    lower.includes("/writers/") ||
    lower.includes("/contributor/") ||
    lower.includes("/contributors/") ||
    lower.includes("/columnist/") ||
    lower.includes("/columnists/") ||
    lower.includes("/staff/") ||
    lower.includes("/people/") ||
    lower.includes("/journalist/") ||
    lower.includes("/users/") ||
    lower.includes("/user/") ||
    lower.includes("/by/") ||
    lower.includes("/@") ||
    (slug.length >= 4 && lower.includes(slug))
  );
}

/**
 * Parses RSS 2.0, Atom 1.0, or JSON Feed 1.0/1.1 cleanly and returns author avatar,
 * bio, distinct authors, and up to `maxArticles` (default 30) normalized articles.
 */
export function parseFeedDocument(
  rawText: string,
  feedUrl: string,
  contentType: string = "",
  maxArticles: number = LAYER1_MAX_ARTICLES
): ParsedFeedDocument | null {
  const trimmed = rawText.slice(0, MAX_FEED_TEXT_CHARS).trimStart();
  if (!trimmed) return null;

  const limit = Math.max(1, Math.min(LAYER1_MAX_ARTICLES, maxArticles));

  // 1. JSON Feed 1.0 / 1.1
  if (
    trimmed.startsWith("{") &&
    (contentType.toLowerCase().includes("json") || trimmed.includes("jsonfeed.org"))
  ) {
    try {
      const data = JSON.parse(trimmed) as {
        version?: string;
        title?: string;
        description?: string;
        icon?: string;
        favicon?: string;
        author?: { name?: string; avatar?: string };
        authors?: Array<{ name?: string; avatar?: string }>;
        items?: Array<{
          id?: string;
          url?: string;
          external_url?: string;
          title?: string;
          summary?: string;
          content_text?: string;
          content_html?: string;
          image?: string;
          banner_image?: string;
          date_published?: string;
          date_modified?: string;
          author?: { name?: string; avatar?: string };
          authors?: Array<{ name?: string; avatar?: string }>;
        }>;
      };
      if (!Array.isArray(data.items)) return null;
      const feedTitle = data.title ? stripTagsAndClean(data.title) : null;
      const bio = cleanExcerpt(data.description, 450);
      const feedAuthorObj = data.authors?.[0] || data.author;
      const feedAuthorName = normalizeAuthorLabel(feedAuthorObj?.name);
      const avatarUrl =
        resolveHttpUrl(feedAuthorObj?.avatar, feedUrl) ||
        resolveHttpUrl(data.icon, feedUrl) ||
        null;

      const articles: Layer1Article[] = [];
      const seenUrls = new Set<string>();
      const distinctAuthorSet = new Set<string>();

      for (const item of data.items) {
        const itemAuthor = normalizeAuthorLabel(item.authors?.[0]?.name || item.author?.name);
        if (itemAuthor) distinctAuthorSet.add(itemAuthor.toLowerCase());
        if (articles.length >= limit) continue;

        const url = resolveHttpUrl(item.url || item.external_url, feedUrl);
        const title = item.title ? stripTagsAndClean(item.title) : "";
        if (!url || !title) continue;
        const urlKey = url.toLowerCase().replace(/\/+$/, "");
        if (seenUrls.has(urlKey)) continue;
        seenUrls.add(urlKey);

        const cover =
          resolveHttpUrl(item.image || item.banner_image, feedUrl) ||
          (item.content_html ? extractFirstImageFromHtmlSnippet(item.content_html, url) : null);

        articles.push({
          title,
          url,
          published_at: normalizeIsoDate(item.date_published || item.date_modified),
          summary: cleanExcerpt(item.summary || item.content_text || item.content_html),
          source_name: feedTitle,
          cover_image_url: cover,
          author_name: itemAuthor || feedAuthorName,
        });
      }

      return {
        format: "json_feed",
        feedUrl,
        title: feedTitle,
        bio,
        avatarUrl,
        authorName: feedAuthorName,
        articles,
        distinctAuthors: Array.from(distinctAuthorSet),
      };
    } catch {
      return null;
    }
  }

  // Reject HTML documents accidentally returned by feed URLs
  if (/^<!doctype\s+html|^<html\b/i.test(trimmed)) {
    return null;
  }

  const isAtom = /<feed\b[^>]*>/i.test(trimmed) && !/<rss\b/i.test(trimmed);
  const isRss = /<rss\b/i.test(trimmed) || /<rdf:RDF\b/i.test(trimmed) || /<channel\b/i.test(trimmed);
  if (!isAtom && !isRss) {
    return null;
  }

  // 2. Atom 1.0
  if (isAtom) {
    const firstEntryIdx = trimmed.search(/<entry\b/i);
    const headerXml = firstEntryIdx >= 0 ? trimmed.slice(0, firstEntryIdx) : trimmed;
    const feedTitle = extractFirstTagBody(headerXml, ["title"]);
    const cleanTitle = feedTitle ? stripTagsAndClean(feedTitle) : null;
    const bio = cleanExcerpt(extractFirstTagBody(headerXml, ["subtitle", "tagline"]), 450);
    const avatarUrl = extractFeedChannelAvatar(headerXml, feedUrl);
    const feedAuthorBlock = /<author\b[^>]*>([\s\S]*?)<\/author>/i.exec(headerXml)?.[1] || "";
    const feedAuthorName = normalizeAuthorLabel(
      extractFirstTagBody(feedAuthorBlock, ["name"]) || feedAuthorBlock
    );

    const articles: Layer1Article[] = [];
    const seenUrls = new Set<string>();
    const distinctAuthorSet = new Set<string>();

    const entryRegex = /<entry\b[^>]*>([\s\S]*?)<\/entry>/gi;
    let match: RegExpExecArray | null;
    while ((match = entryRegex.exec(trimmed)) !== null) {
      const block = match[1];
      const authorBlock = /<author\b[^>]*>([\s\S]*?)<\/author>/i.exec(block)?.[1] || "";
      const itemAuthor = normalizeAuthorLabel(
        extractFirstTagBody(authorBlock, ["name"]) ||
          extractFirstTagBody(block, ["dc:creator"]) ||
          authorBlock
      );
      if (itemAuthor) distinctAuthorSet.add(itemAuthor.toLowerCase());
      if (articles.length >= limit) continue;

      const rawTitle = extractFirstTagBody(block, ["title"]);
      const title = rawTitle ? stripTagsAndClean(rawTitle) : "";
      if (!title) continue;

      let articleUrl: string | null = null;
      const linkRegex = /<link\b[^>]*>/gi;
      let linkMatch: RegExpExecArray | null;
      let fallbackLink: string | null = null;
      while ((linkMatch = linkRegex.exec(block)) !== null) {
        const attrs = parseAttributes(linkMatch[0]);
        if (!attrs.href) continue;
        const rel = (attrs.rel || "alternate").toLowerCase();
        if (rel === "alternate") {
          articleUrl = resolveHttpUrl(attrs.href, feedUrl);
          if (articleUrl) break;
        } else if (!fallbackLink && rel !== "self" && rel !== "replies" && rel !== "enclosure") {
          fallbackLink = resolveHttpUrl(attrs.href, feedUrl);
        }
      }
      articleUrl = articleUrl || fallbackLink;
      if (!articleUrl) continue;

      const urlKey = articleUrl.toLowerCase().replace(/\/+$/, "");
      if (seenUrls.has(urlKey)) continue;
      seenUrls.add(urlKey);

      const publishedAt = normalizeIsoDate(
        extractFirstTagBody(block, ["published", "updated", "dc:date"])
      );
      const summary = cleanExcerpt(extractFirstTagBody(block, ["summary", "content"]));
      const cover = extractMediaCoverFromXmlBlock(block, articleUrl);

      articles.push({
        title,
        url: articleUrl,
        published_at: publishedAt,
        summary,
        source_name: cleanTitle,
        cover_image_url: cover,
        author_name: itemAuthor || feedAuthorName,
      });
    }

    return {
      format: "atom",
      feedUrl,
      title: cleanTitle,
      bio,
      avatarUrl,
      authorName: feedAuthorName,
      articles,
      distinctAuthors: Array.from(distinctAuthorSet),
    };
  }

  // 3. RSS 2.0 / RDF
  const firstItemIdx = trimmed.search(/<item\b/i);
  const headerXml = firstItemIdx >= 0 ? trimmed.slice(0, firstItemIdx) : trimmed;
  const rawChannelTitle = extractFirstTagBody(headerXml, ["title"]);
  const channelTitle = rawChannelTitle ? stripTagsAndClean(rawChannelTitle) : null;
  const bio = cleanExcerpt(
    extractFirstTagBody(headerXml, ["description", "itunes:summary", "itunes:subtitle"]),
    450
  );
  const avatarUrl = extractFeedChannelAvatar(headerXml, feedUrl);
  const channelAuthorName = normalizeAuthorLabel(
    extractFirstTagBody(headerXml, ["itunes:author", "managingEditor", "dc:creator", "author"])
  );

  const articles: Layer1Article[] = [];
  const seenUrls = new Set<string>();
  const distinctAuthorSet = new Set<string>();

  const itemRegex = /<item\b[^>]*>([\s\S]*?)<\/item>/gi;
  let match: RegExpExecArray | null;
  while ((match = itemRegex.exec(trimmed)) !== null) {
    const block = match[1];
    const authorBlock = /<author\b[^>]*>([\s\S]*?)<\/author>/i.exec(block)?.[1] || "";
    const itemAuthor = normalizeAuthorLabel(
      extractFirstTagBody(block, ["dc:creator"]) ||
        extractFirstTagBody(authorBlock, ["name"]) ||
        authorBlock
    );
    if (itemAuthor) distinctAuthorSet.add(itemAuthor.toLowerCase());
    if (articles.length >= limit) continue;

    const rawTitle = extractFirstTagBody(block, ["title"]);
    const title = rawTitle ? stripTagsAndClean(rawTitle) : "";
    if (!title) continue;

    const rawLink =
      extractFirstTagBody(block, ["link"]) ||
      extractFirstTagBody(block, ["guid"]);
    const articleUrl = resolveHttpUrl(rawLink, feedUrl);
    if (!articleUrl) continue;

    const urlKey = articleUrl.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(urlKey)) continue;
    seenUrls.add(urlKey);

    const publishedAt = normalizeIsoDate(
      extractFirstTagBody(block, ["pubDate", "dc:date", "published", "updated"])
    );
    const summary = cleanExcerpt(
      extractFirstTagBody(block, ["description", "content:encoded", "summary"])
    );
    const cover = extractMediaCoverFromXmlBlock(block, articleUrl);

    articles.push({
      title,
      url: articleUrl,
      published_at: publishedAt,
      summary,
      source_name: channelTitle,
      cover_image_url: cover,
      author_name: itemAuthor || channelAuthorName,
    });
  }

  return {
    format: "rss",
    feedUrl,
    title: channelTitle,
    bio,
    avatarUrl,
    authorName: channelAuthorName,
    articles,
    distinctAuthors: Array.from(distinctAuthorSet),
  };
}

/**
 * Extracts `<link rel="alternate" type="application/rss+xml|atom+xml|application/feed+json">`
 * URLs from an HTML page, preserving document order and deduplicating.
 */
export function discoverAlternateFeedUrlsFromHtml(html: string, baseUrl: string): string[] {
  const urls: string[] = [];
  const seen = new Set<string>();
  const linkRegex = /<link\b[^>]*>/gi;
  let m: RegExpExecArray | null;
  while ((m = linkRegex.exec(html)) !== null) {
    const attrs = parseAttributes(m[0]);
    const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
    if (!relTokens.includes("alternate") || !attrs.href) continue;
    const type = (attrs.type || "").toLowerCase().split(";")[0].trim();
    if (
      type !== "application/rss+xml" &&
      type !== "application/atom+xml" &&
      type !== "application/feed+json" &&
      type !== "application/json" &&
      type !== "text/xml"
    ) {
      continue;
    }
    if (type === "application/json" && !attrs.href.toLowerCase().includes("feed")) {
      continue;
    }
    const resolved = resolveHttpUrl(attrs.href, baseUrl);
    if (resolved && !seen.has(resolved)) {
      seen.add(resolved);
      urls.push(resolved);
    }
  }
  return urls;
}

/**
 * Signal-driven discovery of an author profile URL from article HTML:
 *   1. JSON-LD `author.url`
 *   2. `<a rel="author" href="...">`
 *   3. `<meta property="article:author" content="https://...">`
 * ZERO hardcoded publisher domains!
 */
export function extractAuthorProfileUrlFromHtml(
  html: string,
  baseUrl: string,
  authorName?: string | null
): string | null {
  const normHint = (authorName || "").trim().toLowerCase();

  // 1. JSON-LD author.url
  const scriptRegex =
    /<script\b[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi;
  let match: RegExpExecArray | null;
  while ((match = scriptRegex.exec(html)) !== null) {
    const rawJson = match[1].trim();
    if (!rawJson) continue;
    try {
      const parsed = JSON.parse(rawJson) as unknown;
      const stack: unknown[] = [parsed];
      let steps = 0;
      while (stack.length > 0 && steps < 200) {
        steps += 1;
        const node = stack.pop();
        if (!node) continue;
        if (Array.isArray(node)) {
          for (const item of node) stack.push(item);
          continue;
        }
        if (typeof node !== "object") continue;
        const obj = node as Record<string, unknown>;
        const rawType = obj["@type"];
        const isPerson =
          (typeof rawType === "string" && rawType.toLowerCase().endsWith("person")) ||
          (Array.isArray(rawType) &&
            rawType.some((t) => typeof t === "string" && t.toLowerCase().endsWith("person")));

        if (isPerson && typeof obj.url === "string") {
          const personName = typeof obj.name === "string" ? obj.name.trim().toLowerCase() : "";
          if (!normHint || !personName || personName.includes(normHint) || normHint.includes(personName)) {
            const resolved = resolveHttpUrl(obj.url, baseUrl);
            if (resolved) return resolved;
          }
        }
        if (obj.author) stack.push(obj.author);
        if (obj.mainEntity) stack.push(obj.mainEntity);
        if (obj["@graph"]) stack.push(obj["@graph"]);
      }
    } catch {
      // Ignore malformed JSON-LD
    }
  }

  // 2. <a rel="author" href="...">
  const anchorRegex = /<a\b[^>]*\brel\s*=\s*["'][^"']*\bauthor\b[^"']*["'][^>]*>/gi;
  while ((match = anchorRegex.exec(html)) !== null) {
    const attrs = parseAttributes(match[0]);
    const resolved = resolveHttpUrl(attrs.href, baseUrl);
    if (resolved) return resolved;
  }

  // 3. <meta property="article:author" content="https://...">
  const metaRegex = /<meta\b[^>]*>/gi;
  while ((match = metaRegex.exec(html)) !== null) {
    const attrs = parseAttributes(match[0]);
    const key = (attrs.property || attrs.name || "").toLowerCase();
    if (key === "article:author" && attrs.content && /^https?:\/\//i.test(attrs.content)) {
      const resolved = resolveHttpUrl(attrs.content, baseUrl);
      if (resolved) return resolved;
    }
  }

  return null;
}

/**
 * Matches a URL against RSSHub Radar rules (`source` templates -> `target` route).
 */
export function matchRssHubRadarRoute(
  rules: RssHubRadarRulesMap,
  targetUrl: string
): string | null {
  let parsed: URL;
  try {
    parsed = new URL(targetUrl);
  } catch {
    return null;
  }
  const host = parsed.hostname.toLowerCase();
  const hostParts = host.split(".");
  if (hostParts.length < 2) return null;

  // Try matching exact host and apex domain (last 2 or 3 labels)
  const domainCandidates: Array<{ root: string; sub: string }> = [];
  const apex2 = hostParts.slice(-2).join(".");
  const sub2 = hostParts.length > 2 ? hostParts.slice(0, -2).join(".") : ".";
  domainCandidates.push({ root: apex2, sub: sub2 });
  if (sub2 === "www") {
    domainCandidates.push({ root: apex2, sub: "." });
  }
  if (hostParts.length >= 3) {
    const apex3 = hostParts.slice(-3).join(".");
    const sub3 = hostParts.length > 3 ? hostParts.slice(0, -3).join(".") : ".";
    domainCandidates.push({ root: apex3, sub: sub3 });
  }

  const pathname = parsed.pathname.replace(/\/+$/, "") || "/";

  for (const cand of domainCandidates) {
    const domainEntry = rules[cand.root];
    if (!domainEntry || typeof domainEntry !== "object") continue;

    const ruleLists: RssHubRadarRule[][] = [];
    const exactSub = domainEntry[cand.sub];
    if (Array.isArray(exactSub)) ruleLists.push(exactSub);
    if (cand.sub !== "." && Array.isArray(domainEntry["."])) {
      ruleLists.push(domainEntry["."] as RssHubRadarRule[]);
    }

    for (const ruleList of ruleLists) {
      for (const rule of ruleList) {
        if (!rule || !Array.isArray(rule.source) || typeof rule.target !== "string" || !rule.target) {
          continue;
        }
        for (const sourceTemplate of rule.source) {
          const captured = matchRadarPathTemplate(sourceTemplate, pathname);
          if (!captured) continue;
          let resolvedTarget = rule.target;
          let missingParam = false;
          resolvedTarget = resolvedTarget.replace(/:([a-zA-Z0-9_]+)\??/g, (_m, paramName: string) => {
            const val = captured[paramName];
            if (val === undefined) {
              missingParam = true;
              return "";
            }
            return encodeURIComponent(val);
          });
          if (!missingParam && resolvedTarget.startsWith("/")) {
            return resolvedTarget.replace(/\/+/g, "/");
          }
        }
      }
    }
  }
  return null;
}

function matchRadarPathTemplate(
  template: string,
  actualPathname: string
): Record<string, string> | null {
  const cleanTemplate = template.split("?")[0].replace(/\/+$/, "") || "/";
  const cleanActual = actualPathname.replace(/\/+$/, "") || "/";
  const tSegs = cleanTemplate.split("/").filter(Boolean);
  const aSegs = cleanActual.split("/").filter(Boolean);

  if (tSegs.length === 0) {
    return aSegs.length === 0 ? {} : null;
  }

  const params: Record<string, string> = {};
  for (let i = 0; i < tSegs.length; i += 1) {
    const tSeg = tSegs[i];
    if (tSeg === "*") {
      return params;
    }
    if (tSeg.startsWith(":")) {
      const isOptional = tSeg.endsWith("?");
      const name = tSeg.slice(1, isOptional ? -1 : undefined);
      if (i >= aSegs.length) {
        if (isOptional) continue;
        return null;
      }
      params[name] = decodeURIComponent(aSegs[i]);
      continue;
    }
    if (i >= aSegs.length || tSeg.toLowerCase() !== aSegs[i].toLowerCase()) {
      return null;
    }
  }

  if (aSegs.length !== tSegs.length) {
    return null;
  }
  return params;
}

/**
 * Resolves standard protocol-level RSSHub routes (e.g. X/Twitter, GitHub, Medium, YouTube, Mastodon)
 * ONLY when `env.RSSHUB_BASE_URL` is configured. Never hardcodes editorial newspaper lists.
 */
export function buildStandardRssHubRoute(input: {
  domain: string;
  handle?: string | null;
  profileUrl?: string | null;
  sameAs?: string[];
}): string | null {
  const cleanDomain = input.domain.trim().toLowerCase().replace(/^www\./, "");
  const cleanHandle = (input.handle || "").trim().replace(/^@+/, "");

  // 1. X / Twitter protocol route
  if ((cleanDomain === "x.com" || cleanDomain === "twitter.com") && cleanHandle) {
    return `/twitter/user/${encodeURIComponent(cleanHandle)}`;
  }

  // 2. Inspect profileUrl and sameAs for standard platform URLs
  const candidateUrls = [
    ...(input.profileUrl ? [input.profileUrl] : []),
    ...(input.sameAs || []),
  ];
  for (const raw of candidateUrls) {
    let parsed: URL;
    try {
      parsed = new URL(raw);
    } catch {
      continue;
    }
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    const segs = parsed.pathname.split("/").filter(Boolean);

    if ((host === "x.com" || host === "twitter.com") && segs.length === 1) {
      const h = segs[0].replace(/^@+/, "");
      if (/^[a-zA-Z0-9_]{1,15}$/.test(h)) {
        return `/twitter/user/${encodeURIComponent(h)}`;
      }
    }
    if (host === "medium.com" && segs.length >= 1 && segs[0].startsWith("@")) {
      const user = segs[0].slice(1);
      if (user) return `/medium/user/${encodeURIComponent(user)}`;
    }
    if (host === "youtube.com" && segs.length >= 1 && segs[0].startsWith("@")) {
      return `/youtube/user/${encodeURIComponent(segs[0])}`;
    }
    if (host === "github.com" && segs.length === 1) {
      const user = segs[0];
      if (/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(user)) {
        return `/github/repos/${encodeURIComponent(user)}`;
      }
    }
  }

  return null;
}

export function normalizeRssHubBaseUrl(raw?: string | null): string | null {
  const trimmed = (raw || "").trim().replace(/\/+$/, "");
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    return parsed.toString().replace(/\/+$/, "");
  } catch {
    return null;
  }
}

export type RssHubTransport =
  | { kind: "http"; baseUrl: string; cacheSource: string }
  | { kind: "container"; cacheSource: string }
  | { kind: "none" };

export function resolveRssHubTransport(env?: RssHubEnv): RssHubTransport {
  const baseUrl = normalizeRssHubBaseUrl(env?.RSSHUB_BASE_URL);
  if (baseUrl) {
    return { kind: "http", baseUrl, cacheSource: baseUrl };
  }
  if (env?.RSSHUB_CONTAINER) {
    return { kind: "container", cacheSource: RSSHUB_CONTAINER_CACHE_SOURCE };
  }
  return { kind: "none" };
}

async function readCachedRssHubRadarRules(
  env: RssHubEnv | undefined,
  transport: Exclude<RssHubTransport, { kind: "none" }>
): Promise<RssHubRadarRulesMap | null> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return null;
  try {
    const cached = await bucket.get(RADAR_CACHE_R2_KEY);
    if (!cached) return null;
    const parsed = (await cached.json()) as {
      base_url?: string;
      cached_at?: number;
      rules?: RssHubRadarRulesMap;
    };
    const sourceMatches =
      parsed?.base_url === transport.cacheSource ||
      (transport.kind === "container" && !parsed?.base_url);
    if (
      sourceMatches &&
      parsed.rules &&
      typeof parsed.cached_at === "number" &&
      Date.now() - parsed.cached_at < RADAR_CACHE_TTL_MS
    ) {
      return parsed.rules;
    }
  } catch {
    // Fall through to remote/container fetch
  }
  return null;
}

export async function loadRssHubRadarRules(
  env?: RssHubEnv,
  options: { keepWarm?: boolean } = {}
): Promise<RssHubRadarRulesMap | null> {
  const transport = resolveRssHubTransport(env);
  if (transport.kind === "none") return null;

  // 1. Check R2 cache first (24h TTL) so warm lookups never wake RssHubContainer
  const cachedRules = await readCachedRssHubRadarRules(env, transport);
  if (cachedRules) return cachedRules;

  const bucket = env?.CONTENT_BUCKET;

  // 2. Fetch `/api/radar/rules` from HTTP RSSHUB_BASE_URL or serverless RSSHUB_CONTAINER
  if (transport.kind === "container") {
    try {
      const resp = await fetchFromRssHubContainer(env, "/api/radar/rules", {
        keepWarm: options.keepWarm,
        timeoutMs: CONTAINER_RADAR_FETCH_TIMEOUT_MS,
        userAgent: USER_AGENT,
        accept: "application/json",
      });
      if (!resp) return null;
      if (!resp.ok) {
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      const rules = (await resp.json()) as RssHubRadarRulesMap;
      if (!rules || typeof rules !== "object") return null;

      if (bucket) {
        await bucket
          .put(
            RADAR_CACHE_R2_KEY,
            JSON.stringify({
              base_url: transport.cacheSource,
              cached_at: Date.now(),
              rules,
            }),
            { httpMetadata: { contentType: "application/json; charset=utf-8" } }
          )
          .catch(() => {});
      }
      return rules;
    } catch {
      return null;
    }
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), RADAR_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetch(`${transport.baseUrl}/api/radar/rules`, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/json",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return null;
    }
    const rules = (await resp.json()) as RssHubRadarRulesMap;
    if (!rules || typeof rules !== "object") return null;

    if (bucket) {
      await bucket
        .put(
          RADAR_CACHE_R2_KEY,
          JSON.stringify({
            base_url: transport.cacheSource,
            cached_at: Date.now(),
            rules,
          }),
          { httpMetadata: { contentType: "application/json; charset=utf-8" } }
        )
        .catch(() => {});
    }
    return rules;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchAndParseRssHubContainerFeed(
  env: RssHubEnv | undefined,
  routePath: string,
  parseBaseUrl: string,
  options: { timeoutMs?: number; maxArticles?: number; keepWarm?: boolean } = {}
): Promise<ParsedFeedDocument | null> {
  const resp = await fetchFromRssHubContainer(env, routePath, {
    keepWarm: options.keepWarm,
    timeoutMs: options.timeoutMs ?? CONTAINER_FEED_FETCH_TIMEOUT_MS,
    userAgent: USER_AGENT,
    accept:
      "application/rss+xml, application/atom+xml, application/feed+json, application/xml, text/xml;q=0.9, */*;q=0.1",
  });
  if (!resp) return null;
  if (!resp.ok) {
    await resp.body?.cancel().catch(() => {});
    return null;
  }
  try {
    const contentType = resp.headers.get("content-type") || "";
    const text = await resp.text();
    return parseFeedDocument(text, parseBaseUrl, contentType, options.maxArticles);
  } catch {
    return null;
  }
}

export async function fetchAndParseFeed(
  feedUrl: string,
  options: { timeoutMs?: number; maxArticles?: number } = {}
): Promise<ParsedFeedDocument | null> {
  const controller = new AbortController();
  const timeoutMs = options.timeoutMs ?? FEED_FETCH_TIMEOUT_MS;
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetch(feedUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept:
          "application/rss+xml, application/atom+xml, application/feed+json, application/xml, text/xml;q=0.9, */*;q=0.1",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return null;
    }
    const contentType = resp.headers.get("content-type") || "";
    const text = await resp.text();
    return parseFeedDocument(text, resp.url || feedUrl, contentType, options.maxArticles);
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function buildAuthorProfileFeedCandidates(profileUrl: string): string[] {
  const clean = profileUrl.trim().replace(/[?#].*$/, "").replace(/\/+$/, "");
  if (!clean) return [];
  return AUTHOR_PROFILE_FEED_SUFFIXES.map((suffix) => `${clean}${suffix}`);
}

/**
 * Layer 1 orchestrator:
 *   1. RSSHub Radar / standard RSSHub routes (HTTP `env.RSSHUB_BASE_URL` first, else serverless `env.RSSHUB_CONTAINER`).
 *   2. Native RSS / Atom / JSON Feed discovery from author profile HTML & standard profile feed
 *      suffixes (`<profileUrl>/rss`, `<profileUrl>/feed`, etc.).
 *   3. Personal-site `<link rel="alternate">` and common root feed paths (ONLY when `isPersonalSite` is true).
 *
 * Returns up to 30 real parsed articles plus feed avatar/bio/distinctAuthors.
 */
export async function discoverAuthorViaLayer1(
  input: Layer1AuthorDiscoveryInput,
  env?: RssHubEnv
): Promise<Layer1AuthorDiscoveryResult> {
  const maxArticles = input.maxArticles ?? LAYER1_MAX_ARTICLES;
  const transport = resolveRssHubTransport(env);

  // Discover author profile URL dynamically from article HTML if not already provided
  let profileUrl = input.profileUrl || null;
  if (!profileUrl && input.articleHtml && input.articleUrl) {
    profileUrl = extractAuthorProfileUrlFromHtml(
      input.articleHtml,
      input.articleUrl,
      input.authorName
    );
  }

  // 1. RSSHub / RSSHub Radar (HTTP RSSHUB_BASE_URL priority, else serverless RSSHUB_CONTAINER)
  if (transport.kind !== "none") {
    let matchedRoute: string | null = null;
    const callerKeepsWarm = Boolean(env?.RSSHUB_KEEP_WARM);
    let wokeContainerForColdRadar = false;

    try {
      let radarRules = await readCachedRssHubRadarRules(env, transport);
      if (!radarRules) {
        if (transport.kind === "container") {
          // Cold 24h Radar cache: keep warm across the immediate match check so a matched
          // route reuses the same warm container without racing SIGTERM; finally stops it
          // immediately if no route matches or Radar loading fails.
          wokeContainerForColdRadar = !callerKeepsWarm;
          radarRules = await loadRssHubRadarRules(env, { keepWarm: true });
        } else {
          radarRules = await loadRssHubRadarRules(env);
        }
      }

      if (radarRules) {
        const targetCandidates = [profileUrl, input.articleUrl, input.homepageUrl].filter(
          (u): u is string => Boolean(u)
        );
        for (const target of targetCandidates) {
          matchedRoute = matchRssHubRadarRoute(radarRules, target);
          if (matchedRoute) break;
        }
      }
      if (!matchedRoute) {
        matchedRoute = buildStandardRssHubRoute({
          domain: input.domain,
          handle: input.handle,
          profileUrl,
          sameAs: input.sameAs,
        });
      }

      if (matchedRoute) {
        let parsed: ParsedFeedDocument | null = null;
        let reportedFeedUrl: string | null = null;

        if (transport.kind === "http") {
          reportedFeedUrl = `${transport.baseUrl}${matchedRoute}`;
          parsed = await fetchAndParseFeed(reportedFeedUrl, { maxArticles });
        } else {
          const parseBaseUrl =
            profileUrl || input.homepageUrl || input.articleUrl || `https://${input.domain}`;
          // Final RSSHub call for this lookup: pass keepWarm=false outside queue batches so
          // RssHubContainer immediately stops after buffering the feed response body.
          wokeContainerForColdRadar = false;
          parsed = await fetchAndParseRssHubContainerFeed(env, matchedRoute, parseBaseUrl, {
            maxArticles,
            keepWarm: callerKeepsWarm,
          });
        }

        if (parsed && (parsed.articles.length > 0 || parsed.avatarUrl || parsed.bio)) {
          return {
            layer: "rsshub",
            feedUrl: reportedFeedUrl,
            rsshubRoute: matchedRoute,
            profileUrl,
            avatarUrl: parsed.avatarUrl,
            bio: parsed.bio,
            authorName: parsed.authorName,
            articles: parsed.articles.slice(0, maxArticles),
            distinctAuthors: parsed.distinctAuthors,
          };
        }
      }
    } finally {
      if (wokeContainerForColdRadar && transport.kind === "container") {
        await stopRssHubContainer(env).catch(() => {});
      }
    }
  }

  // 2. Native RSS / Atom / JSON Feed candidates (strictly isolated for multi-author writers!)
  const candidateFeeds: string[] = [];
  const seenCandidates = new Set<string>();
  const addCandidate = (url: string | null | undefined) => {
    if (!url) return;
    const clean = url.trim();
    if (!clean || seenCandidates.has(clean)) return;
    seenCandidates.add(clean);
    candidateFeeds.push(clean);
  };

  // 2a. Explicit <link rel="alternate"> from author profile HTML
  if (input.profileHtml && profileUrl) {
    for (const feed of discoverAlternateFeedUrlsFromHtml(input.profileHtml, profileUrl)) {
      if (input.isPersonalSite || isAuthorScopedFeedUrl(feed, input.authorName)) {
        addCandidate(feed);
      }
    }
  }

  // 2b. Explicit <link rel="alternate"> from article HTML (only if personal site or author-scoped!)
  if (input.articleHtml && input.articleUrl) {
    for (const feed of discoverAlternateFeedUrlsFromHtml(input.articleHtml, input.articleUrl)) {
      if (input.isPersonalSite || isAuthorScopedFeedUrl(feed, input.authorName)) {
        addCandidate(feed);
      }
    }
  }

  // 2c. Explicit <link rel="alternate"> from homepage HTML (ONLY for verified personal sites!)
  if (input.isPersonalSite && input.homepageHtml && input.homepageUrl) {
    for (const feed of discoverAlternateFeedUrlsFromHtml(input.homepageHtml, input.homepageUrl)) {
      addCandidate(feed);
    }
  }

  // Try explicitly declared alternate feeds first
  for (const feedCandidate of candidateFeeds) {
    const parsed = await fetchAndParseFeed(feedCandidate, { maxArticles });
    if (parsed) {
      return {
        layer: "native_rss",
        feedUrl: parsed.feedUrl,
        rsshubRoute: null,
        profileUrl,
        avatarUrl: parsed.avatarUrl,
        bio: parsed.bio,
        authorName: parsed.authorName,
        articles: parsed.articles.slice(0, maxArticles),
        distinctAuthors: parsed.distinctAuthors,
      };
    }
  }

  // 2d. Signal-driven standard author profile feed probing (<profileUrl>/rss, <profileUrl>/feed, ...)
  if (profileUrl) {
    const profileCandidates = buildAuthorProfileFeedCandidates(profileUrl).filter(
      (u) => !seenCandidates.has(u)
    );
    if (profileCandidates.length > 0) {
      const probed = await Promise.all(
        profileCandidates.map((u) =>
          fetchAndParseFeed(u, { timeoutMs: PROFILE_PROBE_TIMEOUT_MS, maxArticles })
        )
      );
      const winner = probed.find((p): p is ParsedFeedDocument => Boolean(p));
      if (winner) {
        return {
          layer: "native_rss",
          feedUrl: winner.feedUrl,
          rsshubRoute: null,
          profileUrl,
          avatarUrl: winner.avatarUrl,
          bio: winner.bio,
          authorName: winner.authorName,
          articles: winner.articles.slice(0, maxArticles),
          distinctAuthors: winner.distinctAuthors,
        };
      }
    }
  }

  // 2e. Verified personal site common root feed paths (NEVER executed for multi-author writers!)
  if (input.isPersonalSite) {
    const origin = (() => {
      if (input.homepageUrl) {
        try {
          return new URL(input.homepageUrl).origin;
        } catch {
          // fallback
        }
      }
      return `https://${input.domain}`;
    })();
    const rootCandidates = COMMON_PERSONAL_FEED_PATHS.map((p) => `${origin}${p}`).filter(
      (u) => !seenCandidates.has(u)
    );
    if (rootCandidates.length > 0) {
      const probed = await Promise.all(
        rootCandidates.map((u) =>
          fetchAndParseFeed(u, { timeoutMs: PROFILE_PROBE_TIMEOUT_MS, maxArticles })
        )
      );
      const winner = probed.find((p): p is ParsedFeedDocument => Boolean(p));
      if (winner) {
        return {
          layer: "native_rss",
          feedUrl: winner.feedUrl,
          rsshubRoute: null,
          profileUrl,
          avatarUrl: winner.avatarUrl,
          bio: winner.bio,
          authorName: winner.authorName,
          articles: winner.articles.slice(0, maxArticles),
          distinctAuthors: winner.distinctAuthors,
        };
      }
    }
  }

  return {
    layer: "none",
    feedUrl: candidateFeeds[0] ?? null,
    rsshubRoute: null,
    profileUrl,
    avatarUrl: null,
    bio: null,
    authorName: null,
    articles: [],
    distinctAuthors: [],
  };
}
