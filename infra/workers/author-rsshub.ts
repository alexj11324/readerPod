import { authorFetch } from "./author-budget";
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

import { parseHTML } from "linkedom/worker";
import { parseCompleteCanonicalFeed } from "./feed-parser";
import { substackChannel } from "./rss-only";
import { canonicalizeArticleUrlForDedup, MAX_PERSISTED_AUTHOR_ARTICLES } from "./author-registry";
import {
  sanitizeAuthorDisplayName,
  sanitizeAuthorFeedSourceName,
  sanitizeVerifiedAuthorBio,
} from "./author-hygiene";
import { isCleanAuthorWorkItem } from "./author-firecrawl";
import { validateSafePublicHttpUrl } from "./url-safety";
import { isOriginThrottleOpen, noteOriginHttpResult, withOriginConcurrency } from "./origin-throttle";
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
  /** Kill switch for Google News recall candidates. Candidates still require deterministic/Jev author-attribution verification before entering bibliographies. */
  GOOGLE_NEWS_RECALL_ENABLED?: string;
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
  content_kind?: "podcast" | "video";
  audio_url?: string | null;
  /** Exact feed/archive entrance that surfaced this work; used for catalog provenance only. */
  evidence_url?: string | null;
  /** Author archive/profile identity that caused an RSSHub route to be tried; used to keep cross-platform works from impersonating publisher-archive recovery. */
  evidence_source_url?: string | null;
  /** Explicit per-entry bylines before feed-level fallback; used only for author isolation. */
  byline_authors?: string[];
}

export interface ParsedFeedDocument {
  format: "rss" | "atom" | "json_feed";
  feedUrl: string;
  title: string | null;
  bio: string | null;
  avatarUrl: string | null;
  authorName: string | null;
  /** Exact feed-channel ownership metadata; not per-item byline evidence. */
  channelIdentityNames?: string[];
  articles: Layer1Article[];
  distinctAuthors: string[];
  nextPageUrl?: string | null;
  isSubstackFeed?: boolean;
  /** Raw entries scanned before editorial-noise filtering; lets pagination distinguish empty feeds from filtered pages. */
  scannedEntryCount?: number;
  /** Explicit entry bylines scanned before editorial-noise filtering; used only for feed ownership validation. */
  authorEvidenceNames?: string[];
  /** Per-entry explicit byline groups; ownership is measured by entries containing the target, not raw collaborator mentions. */
  authorEvidenceGroups?: string[][];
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
  /** Skip RSSHub probing when the caller is only completing native discovery from newly available profile HTML. */
  skipRssHub?: boolean;
  /** Optional hook fired as soon as page 1 of a native feed identifies a profileUrl, allowing profile HTML fetch in parallel with RSS pagination. */
  onProfileUrlDiscovered?: (profileUrl: string) => void;
}

export interface Layer1AuthorSourceFeed {
  layer: "rsshub" | "native_rss";
  sourceUrl: string | null;
  feedUrl: string | null;
  rsshubRoute: string | null;
  rsshubRouteSourceUrl?: string | null;
}

export interface Layer1AuthorDiscoveryResult {
  layer: "rsshub" | "native_rss" | "none";
  feedUrl: string | null;
  rsshubRoute: string | null;
  /** Source page whose Radar match produced rsshubRoute; present whether transport is HTTP or container. */
  rsshubRouteSourceUrl?: string | null;
  /** Exact RSSHub transport feed used as discovery evidence; unlike feedUrl this is never exposed as the canonical author subscription feed. */
  discoveryFeedUrl?: string | null;
  discoverySourceUrl?: string | null;
  /** Exact RSSHub route used as discovery evidence, even when it is a social timeline ineligible as a subscription feed. */
  discoveryRsshubRoute?: string | null;
  discoveryRsshubRouteSourceUrl?: string | null;
  profileUrl: string | null;
  avatarUrl: string | null;
  bio: string | null;
  authorName: string | null;
  articles: Layer1Article[];
  distinctAuthors: string[];
  /** All independent author-scoped feeds/routes that contributed to this merged discovery result. */
  sourceFeeds?: Layer1AuthorSourceFeed[];
}

// Apply the limit to distinct works, not to feed rows. Later evidence can
// add explicit coauthors without moving the work or replacing its source.
function feedArticleCollector(limit: number, keyOf = layer1ArticleDedupKey) {
  const articles: Layer1Article[] = [];
  const positions = new Map<string, number>();
  function append(article: Layer1Article): boolean {
    const key = keyOf(article.url);
    if (!key) return false;
    const index = positions.get(key);
    if (index !== undefined) {
      if (article.byline_authors?.length) {
        const current = articles[index];
        const authors = [...(current.byline_authors || [])];
        const normalize = (name: string) => name.trim().normalize("NFC").toLowerCase().replace(/\s+/g, " ");
        const seen = new Set(authors.map(normalize));
        for (const name of article.byline_authors) {
          const normalized = normalize(name);
          if (!normalized || seen.has(normalized)) continue;
          authors.push(name.trim());
          seen.add(normalized);
        }
        if (authors.length > (current.byline_authors?.length ?? 0)) {
          articles[index] = { ...current, byline_authors: authors };
        }
      }
      return false;
    }
    if (articles.length >= limit) return false;
    positions.set(key, articles.length);
    articles.push(article);
    return true;
  }
  return { articles, append };
}

export function mergeLayer1AuthorDiscoveryResults(
  primary: Layer1AuthorDiscoveryResult,
  supplemental: Layer1AuthorDiscoveryResult | null,
  maxArticles = MAX_PERSISTED_AUTHOR_ARTICLES
): Layer1AuthorDiscoveryResult {
  if (!supplemental) return primary;
  const { articles: mergedArticles, append } = feedArticleCollector(maxArticles);
  primary.articles.forEach(append);
  for (const article of supplemental.articles) {
    append({
      ...article,
      evidence_url: article.evidence_url || supplemental.discoveryFeedUrl || supplemental.feedUrl || null,
      evidence_source_url:
        article.evidence_source_url || supplemental.discoverySourceUrl || supplemental.rsshubRouteSourceUrl || null,
    });
  }
  const sourceFeeds: Layer1AuthorSourceFeed[] = [];
  const seenSourceFeeds = new Set<string>();
  for (const result of [primary, supplemental]) {
    const candidates = [...(result.sourceFeeds || []).filter((sourceFeed) => !isXTimelineSourceFeed(sourceFeed))];
    const ownFeed = layer1SourceFeedForResult(
      result,
      result.rsshubRouteSourceUrl || result.discoveryRsshubRouteSourceUrl || result.discoverySourceUrl || result.profileUrl
    );
    if (ownFeed) candidates.push(ownFeed);
    for (const sourceFeed of candidates) {
      const key = `${sourceFeed.layer}:${sourceFeed.feedUrl || ""}:${sourceFeed.rsshubRoute || ""}`.toLowerCase();
      if (seenSourceFeeds.has(key)) continue;
      seenSourceFeeds.add(key);
      sourceFeeds.push(sourceFeed);
    }
  }

  return {
    ...primary,
    avatarUrl: primary.avatarUrl || supplemental.avatarUrl,
    bio: primary.bio || supplemental.bio,
    authorName: primary.authorName || supplemental.authorName,
    articles: mergedArticles,
    distinctAuthors: Array.from(new Set([...primary.distinctAuthors, ...supplemental.distinctAuthors])),
    sourceFeeds,
  };
}

const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const FEED_FETCH_TIMEOUT_MS = 4_000;
const PROFILE_PROBE_TIMEOUT_MS = 2_500;
const PAGINATION_FETCH_TIMEOUT_MS = 2_000;
const DEFAULT_MAX_FEED_PAGES = 4;
const RADAR_FETCH_TIMEOUT_MS = 3_000;
export const CONTAINER_FEED_FETCH_TIMEOUT_MS = 26_000;
const CONTAINER_RADAR_FETCH_TIMEOUT_MS = 12_000;
export const RADAR_CACHE_R2_KEY = "authors/rsshub-radar-rules/v2.json";
export const RSSHUB_CONTAINER_CACHE_SOURCE = "container://rsshub";
const RADAR_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
export const LAYER1_MAX_ARTICLES = 30;

export const COMMON_PERSONAL_FEED_PATHS: readonly string[] = [
  "/feed",
  "/feed/",
  "/rss",
  "/rss.xml",
  "/atom.xml",
  "/feed.atom",
  "/index.xml",
  "/feed.xml",
  "/blog/feed",
];

const AUTHOR_PROFILE_FEED_SUFFIXES: readonly string[] = [
  "/feed/",
  "/rss",
  "/feed",
  "/rss/",
  "/rss.xml",
  "/atom.xml",
  ".rss",
  ".xml",
];

const TRACKING_IMAGE_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|\/stat\?|\/track\?)/i;

const FEED_ICON_OR_FAVICON_RE =
  /(?:favicon|site-icon|apple-touch-icon|mstile|mask-icon|-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:\?.*)?$|\.(?:ico|svg)(?:[?#].*)?$)/i;

const NON_IMAGE_MEDIA_EXT_RE =
  /\.(?:mp3|m4a|ogg|wav|mp4|webm|mov|m3u8|pdf|zip|xml|json|ico|svg)(?:[?#].*)?$/i;

const IMAGE_EXT_RE = /\.(?:jpg|jpeg|png|webp|avif|gif)(?:[?#].*)?$/i;

function decodeHtmlEntities(input: string): string {
  return input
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
    })
    .replace(/&amp;/gi, "&");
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
  if (!cleaned || /^(?:data|javascript|vbscript):/i.test(cleaned)) {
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

function pickUrlFromSrcset(rawSrcset: string | undefined, baseUrl?: string): string | null {
  if (!rawSrcset) return null;
  let bestUrl: string | null = null;
  let bestWidth = -1;
  for (const part of rawSrcset.split(",")) {
    const tokens = part.trim().split(/\s+/).filter(Boolean);
    if (tokens.length === 0) continue;
    const candidate = resolveHttpUrl(tokens[0], baseUrl);
    if (!candidate || TRACKING_IMAGE_RE.test(candidate) || FEED_ICON_OR_FAVICON_RE.test(candidate)) {
      continue;
    }
    const widthMatch = /^(\d+)w$/i.exec(tokens[1] || "");
    const width = widthMatch ? Number.parseInt(widthMatch[1], 10) : 0;
    if (!bestUrl || (width > bestWidth && width <= 1600)) {
      bestUrl = candidate;
      bestWidth = width;
    }
  }
  return bestUrl;
}

function extractFirstImageFromHtmlSnippet(rawHtml: string, baseUrl?: string): string | null {
  const imgRegex = /<img\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = imgRegex.exec(rawHtml)) !== null) {
    const attrs = parseAttributes(match[0]);
    const rawSrcCandidates = [
      attrs.src,
      attrs["data-src"],
      attrs["data-lazy-src"],
      attrs["data-original"],
      attrs["data-image"],
    ];
    let resolved: string | null = null;
    for (const rawSrc of rawSrcCandidates) {
      const candidate = resolveHttpUrl(rawSrc, baseUrl);
      if (candidate && !TRACKING_IMAGE_RE.test(candidate) && !FEED_ICON_OR_FAVICON_RE.test(candidate)) {
        resolved = candidate;
        break;
      }
    }
    if (!resolved) {
      resolved =
        pickUrlFromSrcset(attrs.srcset, baseUrl) ||
        pickUrlFromSrcset(attrs["data-srcset"], baseUrl);
    }
    if (!resolved) continue;
    const width = Number.parseInt(attrs.width || "", 10);
    const height = Number.parseInt(attrs.height || "", 10);
    if ((Number.isFinite(width) && width <= 32) || (Number.isFinite(height) && height <= 32)) {
      continue;
    }
    return resolved;
  }
  return null;
}

/**
 * Extracts the best editorial cover image URL from an RSS `<item>` or Atom `<entry>` XML block.
 * Handles `<media:content>` (both self-closing and paired tags, including nested inside `<media:group>`),
 * `<media:thumbnail>`, `<itunes:image>`, `<enclosure type="image/...">`, `<link rel="enclosure">`,
 * and embedded `<img>` tags across `<content:encoded>`, `<content>`, `<description>`, and `<summary>`.
 */
export function extractFeedItemCoverImage(block: string, baseUrl: string): string | null {
  const candidates: Array<{ url: string; priority: number; width: number }> = [];
  const seenUrls = new Set<string>();

  const pushCandidate = (rawUrl: string, priority: number, rawWidth?: string, rawHeight?: string) => {
    const resolved = resolveHttpUrl(rawUrl, baseUrl);
    if (!resolved || TRACKING_IMAGE_RE.test(resolved) || FEED_ICON_OR_FAVICON_RE.test(resolved)) {
      return;
    }
    const width = Number.parseInt(rawWidth || "", 10);
    const height = Number.parseInt(rawHeight || "", 10);
    if ((Number.isFinite(width) && width <= 32) || (Number.isFinite(height) && height <= 32)) {
      return;
    }
    const key = resolved.toLowerCase();
    if (seenUrls.has(key)) return;
    seenUrls.add(key);
    candidates.push({
      url: resolved,
      priority,
      width: Number.isFinite(width) ? width : 0,
    });
  };

  // 1. <media:content>, <media:thumbnail>, <itunes:image>, <enclosure>
  // Matches self-closing, paired opening tags, and elements nested inside <media:group>.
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
      if (type ? !type.startsWith("image/") : !IMAGE_EXT_RE.test(candidate)) continue;
      pushCandidate(candidate, 2, attrs.width, attrs.height);
      continue;
    }

    if (tagLower.startsWith("<media:content")) {
      const medium = (attrs.medium || "").toLowerCase();
      const type = (attrs.type || "").toLowerCase();
      const explicitlyImage = medium === "image" || type.startsWith("image/");
      if (medium && medium !== "image" && !type.startsWith("image/")) continue;
      if (!medium && type && !type.startsWith("image/")) continue;
      if (!explicitlyImage && NON_IMAGE_MEDIA_EXT_RE.test(candidate)) continue;
      pushCandidate(candidate, 3, attrs.width, attrs.height);
      continue;
    }

    // <media:thumbnail> or <itunes:image>
    if (NON_IMAGE_MEDIA_EXT_RE.test(candidate)) continue;
    pushCandidate(candidate, 1, attrs.width, attrs.height);
  }

  // 2. <link rel="enclosure" type="image/..." href="...">
  const linkRegex = /<link\b[^>]*>/gi;
  while ((m = linkRegex.exec(block)) !== null) {
    const attrs = parseAttributes(m[0]);
    const rel = (attrs.rel || "").toLowerCase();
    const type = (attrs.type || "").toLowerCase();
    if (rel === "enclosure" && type.startsWith("image/") && attrs.href) {
      pushCandidate(attrs.href, 2, attrs.width, attrs.height);
    }
  }

  if (candidates.length > 0) {
    candidates.sort((a, b) => {
      const aSubstantial = a.width === 0 || a.width >= 200 ? 1 : 0;
      const bSubstantial = b.width === 0 || b.width >= 200 ? 1 : 0;
      if (aSubstantial !== bSubstantial) return bSubstantial - aSubstantial;
      if (a.priority !== b.priority) return b.priority - a.priority;
      return b.width - a.width;
    });
    return candidates[0].url;
  }

  // 3. First non-tracking <img> embedded in <content:encoded>, <content>, <description>, or <summary>
  for (const tagName of ["content:encoded", "content", "description", "summary"]) {
    const htmlBody = extractFirstTagBody(block, [tagName]);
    if (!htmlBody) continue;
    const imgUrl = extractFirstImageFromHtmlSnippet(decodeHtmlEntities(htmlBody), baseUrl);
    if (imgUrl) return imgUrl;
  }
  return null;
}

export function buildAuthorSlug(authorName?: string | null): string | null {
  if (!authorName) return null;
  const slug = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/['\u2019]/g, "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return slug.length >= 4 ? slug : null;
}

export function isAuthorScopedFeedUrl(feedUrl: string, authorName?: string | null): boolean {
  const lower = feedUrl.toLowerCase();
  const slug = buildAuthorSlug(authorName) || "";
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

function buildStandardAuthorProfileProbeCandidates(
  domain: string,
  authorName?: string | null
): string[] {
  const cleanDomain = domain.trim().toLowerCase().replace(/^www\./, "").replace(/\/+$/, "");
  if (!cleanDomain || cleanDomain === "x.com" || cleanDomain === "twitter.com") return [];
  const slug = buildAuthorSlug(authorName);
  if (!slug || !slug.includes("-")) return [];
  const candidates = [`https://www.${cleanDomain}/by/${slug}`, `https://${cleanDomain}/by/${slug}`];
  return Array.from(new Set(candidates));
}

/**
 * Generates standard CMS author feed candidates for a publication domain + author name
 * (WordPress `/authors/<slug>/feed/` & `/author/<slug>/feed/`, Ghost `/author/<slug>/rss/`,
 * editorial `/profile/<slug>/rss`). Purely convention-based — ZERO hardcoded publisher domains.
 */
export function buildStandardCmsAuthorFeedCandidates(
  domain: string,
  authorName?: string | null
): string[] {
  const cleanDomain = domain.trim().toLowerCase().replace(/^www\./, "").replace(/\/+$/, "");
  if (!cleanDomain || cleanDomain === "x.com" || cleanDomain === "twitter.com") return [];
  const slug = buildAuthorSlug(authorName);
  // Require a multi-word human slug (contains "-") to avoid probing generic single-word paths.
  if (!slug || !slug.includes("-")) return [];

  const urls: string[] = [
    `https://${cleanDomain}/authors/${slug}/feed/`,
    `https://${cleanDomain}/author/${slug}/feed/`,
  ];

  // Probe www.<domain> in parallel for standard 2-3 label publication domains in case apex doesn't redirect cleanly.
  if (cleanDomain.split(".").length <= 3) {
    urls.push(
      `https://www.${cleanDomain}/authors/${slug}/feed/`,
      `https://www.${cleanDomain}/author/${slug}/feed/`
    );
  }

  urls.push(
    `https://${cleanDomain}/author/${slug}/rss/`,
    `https://${cleanDomain}/profile/${slug}/rss`
  );

  return Array.from(new Set(urls));
}

/**
 * Derives the parent author profile HTML URL from an author-scoped feed URL
 * (e.g., `https://www.example.org/authors/jane-doe/feed/` -> `https://www.example.org/authors/jane-doe/`).
 */
export function deriveProfileUrlFromAuthorFeedUrl(feedUrl: string): string | null {
  try {
    const parsed = new URL(feedUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.search = "";
    parsed.hash = "";
    let pathname = parsed.pathname;
    if (/\/(?:feed|rss|rss\.xml|atom\.xml|feed\.xml|index\.xml)\/?$/i.test(pathname)) {
      pathname = pathname.replace(/\/(?:feed|rss|rss\.xml|atom\.xml|feed\.xml|index\.xml)\/?$/i, "/");
    } else if (/\.(?:rss|xml)$/i.test(pathname)) {
      pathname = pathname.replace(/\.(?:rss|xml)$/i, "");
    } else {
      return null;
    }
    if (!pathname || pathname === "/") return null;
    parsed.pathname = pathname;
    return parsed.toString();
  } catch {
    return null;
  }
}

function authorNameTokens(rawName: string): string[] {
  return rawName
    .normalize("NFKD")
    .toLowerCase()
    .replace(/i\u0307/g, "i")
    .replace(/[^\p{L}\p{M}\p{N}\s]+/gu, " ")
    .split(/\s+/)
    .filter(Boolean);
}

function normalizedAuthorNameForFeed(rawName: string): string {
  return authorNameTokens(rawName).join(" ");
}

function authorChannelTitleMatchesTarget(targetAuthor: string, channelTitle: string): boolean {
  const targetTokens = authorNameTokens(targetAuthor);
  const channelTokens = authorNameTokens(channelTitle);
  if (targetTokens.length === 0 || channelTokens.length < targetTokens.length) return false;
  const target = targetTokens.join(" ");
  for (let index = 0; index + targetTokens.length <= channelTokens.length; index += 1) {
    if (channelTokens.slice(index, index + targetTokens.length).join(" ") === target) return true;
  }
  return false;
}

function feedUrlHasEponymousPersonalIdentityEvidence(targetAuthor: string, feedUrl: string | null | undefined): boolean {
  const targetCompact = normalizedAuthorNameForFeed(targetAuthor).replace(/\s+/g, "");
  if (!targetCompact) return false;
  try {
    const hostname = new URL(feedUrl || "").hostname.toLowerCase().replace(/^www\./, "");
    return hostname
      .split(".")
      .some((label) => label.replace(/[^a-z0-9]/g, "") === targetCompact);
  } catch {
    return false;
  }
}

function authorNamesMatchForFeed(
  targetAuthor: string,
  candidateAuthor: string,
  context?: { feedUrl?: string | null; channelIdentityNames?: string[] | null }
): boolean {
  const normTarget = normalizedAuthorNameForFeed(targetAuthor);
  if (!normTarget) return false;
  const candidates = [candidateAuthor, ...candidateAuthor.split(/\s*(?:\||;|,|\/|&|\s+and\s+)\s*/i)];
  return candidates.some((candidate) => {
    const normCandidate = normalizedAuthorNameForFeed(candidate);
    if (!normCandidate) return false;
    if (normCandidate === normTarget) return true;
    const targetTokens = normTarget.split(/\s+/).filter(Boolean);
    const candidateTokens = normCandidate.split(/\s+/).filter(Boolean);
    // Single-name bylines are weak evidence on shared publications, but can verify a feed on an
    // eponymous personal domain (for example "scott" on scottaaronson.blog).
    const channelProvesExactTarget = Boolean(
      (context?.channelIdentityNames || []).some((name) => normalizedAuthorNameForFeed(name) === normTarget)
    );
    return Boolean(
      candidateTokens.length === 1 &&
        targetTokens.length >= 2 &&
        candidateTokens[0] === targetTokens[0] &&
        (channelProvesExactTarget ||
          (context?.feedUrl && feedUrlHasEponymousPersonalIdentityEvidence(targetAuthor, context.feedUrl)))
    );
  });
}

/**
 * Verifies a parsed feed actually belongs to the requested author on a multi-author publication
 * (guards against misconfigured CMSes serving a site-wide feed on an unknown author slug).
 */
export function isFeedAuthoredByTarget(
  parsed: ParsedFeedDocument,
  authorName?: string | null,
  options?: { profileScopedFeedUrl?: boolean }
): boolean {
  if ((parsed.scannedEntryCount ?? parsed.articles.length) === 0) return false;
  const target = (authorName || "").trim();
  if (!target) return true;

  const evidenceGroups = (parsed.authorEvidenceGroups || [])
    .map((group) => group.filter((name) => Boolean(name && name.trim())))
    .filter((group) => group.length > 0);
  if (evidenceGroups.length > 0) {
    const targetEntryCount = evidenceGroups.filter((group) =>
      group.some((name) => authorNamesMatchForFeed(target, name, { feedUrl: parsed.feedUrl, channelIdentityNames: parsed.channelIdentityNames }))
    ).length;
    return targetEntryCount > 0;
  }

  // Channel-level RSS managingEditor/feed author fallback is not per-work authorship evidence.
  // Missing item bylines are neutral as conflict evidence, but they are not positive ownership
  // proof: some CMSes serve a site-wide feed on unknown author slugs. Multi-author feeds need
  // at least one target-bearing entry before their items may enter the canonical bibliography.
  const evidenceNames = (parsed.authorEvidenceNames || []).filter((name) => Boolean(name && name.trim()));
  if (evidenceNames.length > 0) {
    const matchCount = evidenceNames.filter((name) => authorNamesMatchForFeed(target, name, { feedUrl: parsed.feedUrl, channelIdentityNames: parsed.channelIdentityNames })).length;
    return matchCount > 0;
  }

  if ((parsed.channelIdentityNames || []).some((name) => authorNamesMatchForFeed(target, name, { feedUrl: parsed.feedUrl }))) {
    return true;
  }

  // Some valid author-feed CMSes omit per-item dc:creator because the author-branded channel
  // itself is the ownership evidence. Accept that positive channel signal only together with an
  // author-scoped feed URL; a generic site-wide title on an unknown author slug remains rejected.
  if (
    parsed.title &&
    authorChannelTitleMatchesTarget(target, parsed.title) &&
    (options?.profileScopedFeedUrl === true || isAuthorScopedFeedUrl(parsed.feedUrl, target))
  ) {
    return true;
  }
  return false;
}

/**
 * Channel metadata is author profile evidence only when the channel itself is owned by or
 * scoped to that writer. A mixed publisher feed can be a valid work source because one entry
 * carries the target byline while its description/image still describe the publication, not the person.
 */
export function feedChannelMetadataBelongsToAuthor(
  parsed: ParsedFeedDocument,
  authorName?: string | null,
  options?: { profileScopedFeedUrl?: boolean }
): boolean {
  const target = (authorName || "").trim();
  if (!target) return false;
  const normalizedTarget = normalizedAuthorNameForFeed(target);
  if (!normalizedTarget) return false;
  if ((parsed.channelIdentityNames || []).some((name) => normalizedAuthorNameForFeed(name) === normalizedTarget)) {
    return true;
  }
  if ((parsed.authorName || "").trim() && authorNamesMatchForFeed(target, parsed.authorName || "", {
    feedUrl: parsed.feedUrl,
    channelIdentityNames: parsed.channelIdentityNames,
  })) {
    return true;
  }
  return Boolean(
    parsed.title &&
      authorChannelTitleMatchesTarget(target, parsed.title) &&
      (options?.profileScopedFeedUrl === true || isAuthorScopedFeedUrl(parsed.feedUrl, target))
  );
}

// A writer's own column may carry sporadic guest posts. Their explicit credits
// exclude those posts without disqualifying unsigned entries from the column.
export function isNamedAuthorColumn(url: string, authorName: string): boolean {
  try {
    const match = new URL(url).pathname.match(
      /\/(?:authors?|contributors?|writers?|people|profiles?|by|staff|team|columnists?)\/([^/]+)(?:\/|$)/i
    );
    const target = normalizedAuthorNameForFeed(authorName);
    return Boolean(target && match && normalizedAuthorNameForFeed(decodeURIComponent(match[1])) === target);
  } catch {
    return false;
  }
}

function layer1ArticleMatchesTargetByline(
  article: Layer1Article,
  input: {
    authorName?: string | null;
    isPersonalSite: boolean;
    channelIdentityNames?: string[] | null;
    hasConflictingExplicitAuthorEvidence?: boolean;
  }
): boolean {
  const target = (input.authorName || "").trim();
  if (!target) return true;
  const explicitBylines = (article.byline_authors || []).filter((name) => Boolean(name && name.trim()));
  if (explicitBylines.length === 0) {
    return !input.hasConflictingExplicitAuthorEvidence || isNamedAuthorColumn(article.evidence_url || "", target);
  }
  return explicitBylines.some((name) => authorNamesMatchForFeed(target, name, { feedUrl: article.evidence_url, channelIdentityNames: input.channelIdentityNames }));
}

function filterLayer1ArticlesForTargetByline(
  articles: ReadonlyArray<Layer1Article>,
  input: {
    authorName?: string | null;
    isPersonalSite: boolean;
    channelIdentityNames?: string[] | null;
    hasConflictingExplicitAuthorEvidence?: boolean;
  }
): Layer1Article[] {
  return articles.filter((article) => layer1ArticleMatchesTargetByline(article, input));
}

export function filterParsedFeedArticlesForTargetByline(
  parsed: ParsedFeedDocument,
  articles: ReadonlyArray<Layer1Article>,
  input: { authorName?: string | null; isPersonalSite: boolean }
): Layer1Article[] {
  return filterLayer1ArticlesForTargetByline(articles, {
    ...input,
    channelIdentityNames: parsed.channelIdentityNames || [],
  });
}

/**
 * Parses RSS 2.0, Atom 1.0, or JSON Feed 1.0/1.1 cleanly and returns author avatar,
 * bio, distinct authors, and up to `maxArticles` (default 30) normalized articles.
 */
export function parseFeedDocument(
  rawText: string,
  feedUrl: string,
  contentType: string = "",
  maxArticles: number = LAYER1_MAX_ARTICLES,
  targetAuthor?: { authorName?: string | null; isPersonalSite?: boolean },
  requestedFeedUrl: string = feedUrl
): ParsedFeedDocument | null {
  // LAYER1_MAX_ARTICLES is the default budget for lightweight feed discovery, not a
  // ceiling on caller-supplied budgets: author bibliography recall callers pass
  // MAX_PERSISTED_AUTHOR_ARTICLES because capping a 500-item author archive feed at 30
  // is exactly the exact-30 completion fingerprint Issue #12 forbids.
  const limit = Math.max(1, maxArticles);
  // A publisher feed can contain thousands of unrelated posts before the first
  // target byline. Apply the caller's limit to matches, inside the parser's byte budget.
  const canonical = parseCompleteCanonicalFeed(rawText, feedUrl, undefined, contentType, {
    preserveDuplicateUrls: true,
  });
  if (!canonical) return null;

  // A publication can redirect its native feed to a custom domain or vice versa.
  // Only trust channel-level XML metadata, never references in an entry or a title.
  const isSubstackFeed = substackChannel(canonical.generator, requestedFeedUrl, feedUrl);

  const filterAvatar = (url: string | null): string | null => {
    if (!url) return null;
    if (TRACKING_IMAGE_RE.test(url) || FEED_ICON_OR_FAVICON_RE.test(url)) return null;
    return url;
  };

  const { articles, append } = feedArticleCollector(limit);
  const authorEvidenceNames: string[] = [];
  const authorEvidenceGroups: string[][] = [];
  const channelIdentityNames = canonical.channel_identity_names || [];
  const targetName = (targetAuthor?.authorName || "").trim();
  const hasConflictingExplicitAuthorEvidence = Boolean(
    targetName &&
      canonical.distinct_authors.some(
        (name) => !authorNamesMatchForFeed(targetName, name, { feedUrl, channelIdentityNames })
      )
  );
  const targetInput = {
    authorName: targetAuthor?.authorName,
    isPersonalSite: targetAuthor?.isPersonalSite === true,
    channelIdentityNames,
    hasConflictingExplicitAuthorEvidence,
  };
  for (const entry of canonical.entries) {
    // Atom/JSON can inherit the channel author. It is not an explicit article credit.
    const credits = entry.has_explicit_authorship ? entry.authors : [];
    authorEvidenceNames.push(...entry.authors);
    authorEvidenceGroups.push([...entry.authors]);
    if (articles.length >= limit && !credits.length) continue;
    // A named column can omit repeated signatures, but an inherited credit
    // naming a different writer still rules the item out.
    if (targetName && !entry.has_explicit_authorship && entry.authors.length &&
        !entry.authors.some(name => authorNamesMatchForFeed(targetName, name, { feedUrl, channelIdentityNames }))) {
      continue;
    }
    const audioUrl =
      entry.podcast?.audio_url ||
      entry.enclosures.find((enclosure) => {
        const mime = (enclosure.type || "").toLowerCase();
        return mime.startsWith("audio/") || /\.(?:mp3|m4a|ogg|wav|aac)(?:[?#]|$)/i.test(enclosure.url);
      })?.url ||
      null;
    const hasVideoAttachment = entry.enclosures.some((enclosure) => {
      const mime = (enclosure.type || "").toLowerCase();
      return mime.startsWith("video/") || /\.(?:mp4|m4v|mov|webm)(?:[?#]|$)/i.test(enclosure.url);
    });
    const feedHost = (() => {
      try {
        return new URL(feedUrl).hostname.toLowerCase().replace(/^www\./, "");
      } catch {
        return "";
      }
    })();
    const rawEntrySourceName = entry.source_name || canonical.title;
    const sourceAuthorHint = targetName || entry.primary_author || canonical.author_name || null;
    const cleanedSourceName =
      rawEntrySourceName && sourceAuthorHint
        ? sanitizeAuthorFeedSourceName(rawEntrySourceName, sourceAuthorHint, feedHost)
        : rawEntrySourceName;
    const candidate: Layer1Article = {
      title: entry.title,
      url: entry.url,
      published_at: entry.published_at,
      summary: cleanExcerpt(entry.summary_text || entry.content_text || entry.summary_html || entry.content_html),
      source_name: cleanedSourceName || rawEntrySourceName,
      cover_image_url: filterAvatar(entry.cover_image_url),
      author_name: entry.primary_author || (entry.has_explicit_authorship ? null : canonical.author_name),
      content_kind: audioUrl ? "podcast" : hasVideoAttachment ? "video" : undefined,
      audio_url: audioUrl,
      evidence_url: feedUrl,
      byline_authors: credits.length > 0 ? [...credits] : undefined,
    };
    // Filter explicit wrong-author rows and noise before occupying the limited feed slots;
    // otherwise catalog/event rows or mismatched bylines can starve valid older target works.
    if (!layer1ArticleMatchesTargetByline(candidate, targetInput)) continue;
    if (!isCleanAuthorWorkItem(candidate, { isPersonalSite: true })) continue;
    append(candidate);
  }

  const feedDomain = (() => {
    try {
      return new URL(feedUrl).hostname.toLowerCase().replace(/^www\./, "");
    } catch {
      return "";
    }
  })();
  const cleanChannelAuthorName = canonical.author_name
    ? sanitizeAuthorDisplayName(canonical.author_name, feedDomain) || canonical.author_name
    : null;
  const rawChannelBio = cleanExcerpt(canonical.description, 450);
  const verifiedChannelBio = sanitizeVerifiedAuthorBio(rawChannelBio, articles, {
    authorName: targetName || cleanChannelAuthorName,
    domain: feedDomain,
  });

  return {
    format: canonical.format === "json" ? "json_feed" : canonical.format === "atom" ? "atom" : "rss",
    feedUrl,
    title: canonical.title,
    bio: verifiedChannelBio,
    avatarUrl: filterAvatar(canonical.avatar_url),
    authorName: cleanChannelAuthorName,
    channelIdentityNames,
    articles,
    distinctAuthors: canonical.distinct_authors,
    ...(isSubstackFeed ? { isSubstackFeed: true } : {}),
    nextPageUrl: isSubstackFeed ? null : canonical.next_page_url,
    scannedEntryCount: canonical.entries.length,
    authorEvidenceNames,
    authorEvidenceGroups,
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
function buildStandardRssHubRouteMatches(input: {
  domain: string;
  handle?: string | null;
  profileUrl?: string | null;
  sameAs?: string[];
}): Array<{ route: string; sourceUrl: string | null }> {
  const cleanDomain = input.domain.trim().toLowerCase().replace(/^www\./, "");
  const cleanHandle = (input.handle || "").trim().replace(/^@+/, "");
  const matches: Array<{ route: string; sourceUrl: string | null }> = [];
  const seenRoutes = new Set<string>();
  const addMatch = (route: string, sourceUrl: string | null) => {
    if (seenRoutes.has(route)) return;
    seenRoutes.add(route);
    matches.push({ route, sourceUrl });
  };

  // 1. X / Twitter protocol route when X itself is the requested domain
  if ((cleanDomain === "x.com" || cleanDomain === "twitter.com") && cleanHandle) {
    addMatch(`/twitter/user/${encodeURIComponent(cleanHandle)}`, input.profileUrl || null);
  }

  // 2. Inspect profileUrl and every verified sameAs identity for standard platform URLs.
  //    One author may legitimately have several independent subscription sources; do not
  //    collapse the identity graph to whichever platform happens to appear first.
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
        addMatch(`/twitter/user/${encodeURIComponent(h)}`, raw);
      }
    }
    if (host === "medium.com" && segs.length >= 1 && segs[0].startsWith("@")) {
      const user = segs[0].slice(1);
      if (user) addMatch(`/medium/user/${encodeURIComponent(user)}`, raw);
    }
    if (host === "youtube.com" && segs.length >= 1 && segs[0].startsWith("@")) {
      addMatch(`/youtube/user/${encodeURIComponent(segs[0])}`, raw);
    }
    if (host === "github.com" && segs.length === 1) {
      const user = segs[0];
      if (/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(user)) {
        addMatch(`/github/repos/${encodeURIComponent(user)}`, raw);
      }
    }
  }

  return matches;
}

function buildStandardRssHubRouteMatch(input: {
  domain: string;
  handle?: string | null;
  profileUrl?: string | null;
  sameAs?: string[];
}): { route: string; sourceUrl: string | null } | null {
  return buildStandardRssHubRouteMatches(input)[0] ?? null;
}

export function isXTimelineRssHubRoute(route: string | null | undefined): boolean {
  return Boolean(route && /^\/twitter\/user\//i.test(route));
}

/**
 * Unauthenticated serverless `RssHubContainer` (`RSSHUB_BASE_URL` unset) lacks upstream
 * Twitter/X and Facebook session cookies, so probing those social routes on it always
 * fails with HTTP 503 and destabilizes the container. HTTP `RSSHUB_BASE_URL` transports
 * keep full support.
 */
export function isRssHubContainerUnsupportedSocialRoute(route: string | null | undefined): boolean {
  if (!route) return false;
  let normalized = route.trim();
  if (/^rsshub:\/\//i.test(normalized)) {
    normalized = normalized.slice("rsshub://".length);
  }
  normalized = `/${normalized.replace(/^\/+/, "")}`;
  return /^\/(?:twitter|x|facebook)(?:\/|$)/i.test(normalized);
}

function layer1ArticleDedupKey(url: string): string {
  return canonicalizeArticleUrlForDedup(url) || url.trim().toLowerCase().replace(/\/+$/, "");
}

export function buildStandardRssHubRoute(input: {
  domain: string;
  handle?: string | null;
  profileUrl?: string | null;
  sameAs?: string[];
}): string | null {
  return buildStandardRssHubRouteMatch(input)?.route ?? null;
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
    const resp = await authorFetch(`${transport.baseUrl}/api/radar/rules`, {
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
  options: { timeoutMs?: number; maxArticles?: number; keepWarm?: boolean; authorName?: string | null; isPersonalSite?: boolean } = {}
): Promise<ParsedFeedDocument | null> {
  if (isRssHubContainerUnsupportedSocialRoute(routePath)) return null;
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
    return parseFeedDocument(text, parseBaseUrl, contentType, options.maxArticles, {
      authorName: options.authorName,
      isPersonalSite: options.isPersonalSite,
    });
  } catch {
    return null;
  }
}

export async function fetchAndParseFeed(
  feedUrl: string,
  options: { timeoutMs?: number; maxArticles?: number; signal?: AbortSignal; authorName?: string | null; isPersonalSite?: boolean; allowPrivateInitialUrl?: boolean } = {}
): Promise<ParsedFeedDocument | null> {
  if (options.signal?.aborted) return null;
  const controller = new AbortController();
  const timeoutMs = options.timeoutMs ?? FEED_FETCH_TIMEOUT_MS;
  let timer: ReturnType<typeof setTimeout> | null = null;
  const armTimeout = () => {
    if (!timer) timer = setTimeout(() => controller.abort(), timeoutMs);
  };
  const onExternalAbort = () => controller.abort();
  options.signal?.addEventListener("abort", onExternalAbort, { once: true });
  try {
    let currentUrl = feedUrl;
    let trustedInitialOrigin: string | null = null;
    if (options.allowPrivateInitialUrl === true) {
      try {
        const initial = new URL(feedUrl);
        if ((initial.protocol === "http:" || initial.protocol === "https:") && !initial.username && !initial.password) {
          trustedInitialOrigin = initial.origin;
        }
      } catch {
        return null;
      }
    }
    for (let hop = 0; hop < 4; hop += 1) {
      let validated = validateSafePublicHttpUrl(currentUrl);
      if (!validated.ok && trustedInitialOrigin) {
        try {
          const initial = new URL(currentUrl);
          if (
            initial.origin === trustedInitialOrigin &&
            (initial.protocol === "http:" || initial.protocol === "https:") &&
            !initial.username &&
            !initial.password
          ) {
            validated = { ok: true, url: initial };
          }
        } catch {
          // fall through to rejection below
        }
      }
      if (!validated.ok) return null;
      currentUrl = validated.url.toString();
      if (isOriginThrottleOpen(currentUrl)) return null;
      const resp = await withOriginConcurrency(currentUrl, () => {
        armTimeout();
        return authorFetch(currentUrl, {
          method: "GET",
          redirect: "manual",
          signal: controller.signal,
          headers: {
            "User-Agent": USER_AGENT,
            Accept:
              "application/rss+xml, application/atom+xml, application/feed+json, application/xml, text/xml;q=0.9, */*;q=0.1",
          },
        });
      });
      if (resp.status >= 300 && resp.status < 400) {
        const location = resp.headers.get("location");
        await resp.body?.cancel().catch(() => {});
        if (!location) return null;
        let redirected = validateSafePublicHttpUrl(location, currentUrl);
        if (!redirected.ok && trustedInitialOrigin) {
          try {
            const candidate = new URL(location, currentUrl);
            if (candidate.origin === trustedInitialOrigin && !candidate.username && !candidate.password) {
              redirected = { ok: true, url: candidate };
            }
          } catch {
            // fall through to rejection below
          }
        }
        if (!redirected.ok) return null;
        currentUrl = redirected.url.toString();
        continue;
      }
      if (!resp.ok) {
        noteOriginHttpResult(currentUrl, resp.status, resp.headers.get("retry-after"));
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      noteOriginHttpResult(currentUrl, resp.status);
      const contentType = resp.headers.get("content-type") || "";
      const text = await resp.text();
      return parseFeedDocument(text, currentUrl, contentType, options.maxArticles, {
        authorName: options.authorName,
        isPersonalSite: options.isPersonalSite,
      }, feedUrl);
    }
    return null;
  } catch {
    return null;
  } finally {
    if (timer) clearTimeout(timer);
    options.signal?.removeEventListener("abort", onExternalAbort);
  }
}

async function raceFirstValidFeed(
  urls: string[],
  options: { timeoutMs: number; maxArticles: number; authorName?: string | null; isPersonalSite?: boolean },
  validate: (doc: ParsedFeedDocument, requestedUrl: string) => boolean
): Promise<ParsedFeedDocument | null> {
  if (urls.length === 0) return null;
  const controllers = urls.map(() => new AbortController());
  return new Promise((resolve) => {
    let settled = 0;
    let resolved = false;
    const finish = (winner: ParsedFeedDocument | null) => {
      if (resolved) return;
      resolved = true;
      for (const c of controllers) {
        try {
          c.abort();
        } catch {
          // Ignore abort errors
        }
      }
      resolve(winner);
    };
    urls.forEach((url, idx) => {
      fetchAndParseFeed(url, {
        timeoutMs: options.timeoutMs,
        maxArticles: options.maxArticles,
        signal: controllers[idx].signal,
        authorName: options.authorName,
        isPersonalSite: options.isPersonalSite,
      })
        .then((doc) => {
          if (!resolved && doc && validate(doc, url)) {
            finish(doc);
            return;
          }
          settled += 1;
          if (settled === urls.length) finish(null);
        })
        .catch(() => {
          settled += 1;
          if (settled === urls.length) finish(null);
        });
    });
  });
}

export function buildPaginatedFeedUrl(baseFeedUrl: string, pageNumber: number): string | null {
  if (!Number.isInteger(pageNumber) || pageNumber < 2) return null;
  try {
    const parsed = new URL(baseFeedUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    if (parsed.searchParams.has("paged") || parsed.searchParams.has("page")) return null;
    parsed.searchParams.set("paged", String(pageNumber));
    return parsed.toString();
  } catch {
    return null;
  }
}

async function paginateParsedFeed(
  firstPage: ParsedFeedDocument,
  options: {
    maxArticles?: number;
    maxPages?: number;
    paginationTimeoutMs?: number;
    authorName?: string | null;
    isPersonalSite?: boolean;
  } = {}
): Promise<ParsedFeedDocument> {
  const maxArticles = Math.max(1, Math.min(MAX_PERSISTED_AUTHOR_ARTICLES, options.maxArticles ?? LAYER1_MAX_ARTICLES));
  const maxPages = Math.max(1, Math.min(6, options.maxPages ?? DEFAULT_MAX_FEED_PAGES));
  const paginationTimeoutMs = options.paginationTimeoutMs ?? PAGINATION_FETCH_TIMEOUT_MS;

  if (
    firstPage.isSubstackFeed ||
    maxPages <= 1 ||
    (firstPage.scannedEntryCount ?? firstPage.articles.length) === 0 ||
    firstPage.articles.length >= maxArticles
  ) {
    return firstPage;
  }

  const { articles: mergedArticles, append } = feedArticleCollector(maxArticles);
  firstPage.articles.forEach(append);
  const distinctAuthorSet = new Set<string>(firstPage.distinctAuthors);
  const visitedFeedUrls = new Set<string>([firstPage.feedUrl.trim().toLowerCase()]);
  let currentNextUrl = firstPage.nextPageUrl || null;

  for (let page = 2; page <= maxPages; page += 1) {
    if (mergedArticles.length >= maxArticles) break;

    let nextUrl: string | null = null;
    if (currentNextUrl && !visitedFeedUrls.has(currentNextUrl.trim().toLowerCase())) {
      nextUrl = currentNextUrl;
    } else if (firstPage.format !== "json_feed") {
      nextUrl = buildPaginatedFeedUrl(firstPage.feedUrl, page);
    }
    if (!nextUrl) break;

    const nextKey = nextUrl.trim().toLowerCase();
    if (visitedFeedUrls.has(nextKey)) break;
    visitedFeedUrls.add(nextKey);

    const parsedPage = await fetchAndParseFeed(nextUrl, {
      timeoutMs: paginationTimeoutMs,
      // Repeated entries at the front of the next page do not consume free slots.
      maxArticles,
      authorName: options.authorName,
      isPersonalSite: options.isPersonalSite,
    });
    if (!parsedPage || (parsedPage.scannedEntryCount ?? parsedPage.articles.length) === 0) {
      // Stop immediately on 404 / error / truly empty page. A page whose entries were all
      // editorial noise may still link forward to older valid works.
      break;
    }

    let addedCount = 0;
    for (const author of parsedPage.distinctAuthors) {
      distinctAuthorSet.add(author);
    }
    for (const article of parsedPage.articles) {
      if (append(article)) addedCount += 1;
    }

    currentNextUrl = parsedPage.nextPageUrl || null;
    if (currentNextUrl && visitedFeedUrls.has(currentNextUrl.trim().toLowerCase())) {
      currentNextUrl = null;
      break;
    }
    // A repeated guessed page ends the walk. A fresh explicit next link
    // can lead to older works even if every visible row overlapped.
    if (!currentNextUrl && addedCount === 0 && parsedPage.articles.length > 0) break;
  }

  return {
    ...firstPage,
    articles: mergedArticles,
    nextPageUrl: currentNextUrl,
    distinctAuthors: Array.from(distinctAuthorSet),
  };
}

export async function fetchAndParseFeedWithPagination(
  feedUrl: string,
  options: {
    timeoutMs?: number;
    paginationTimeoutMs?: number;
    maxArticles?: number;
    maxPages?: number;
    authorName?: string | null;
    isPersonalSite?: boolean;
  } = {}
): Promise<ParsedFeedDocument | null> {
  const firstPage = await fetchAndParseFeed(feedUrl, {
    timeoutMs: options.timeoutMs,
    maxArticles: options.maxArticles,
    authorName: options.authorName,
    isPersonalSite: options.isPersonalSite,
  });
  if (!firstPage) return null;
  return paginateParsedFeed(firstPage, {
    maxArticles: options.maxArticles,
    maxPages: options.maxPages,
    paginationTimeoutMs: options.paginationTimeoutMs,
    authorName: options.authorName,
    isPersonalSite: options.isPersonalSite,
  });
}

function buildAuthorProfileFeedCandidates(profileUrl: string): string[] {
  const clean = profileUrl.trim().replace(/[?#].*$/, "").replace(/\/+$/, "");
  if (!clean) return [];
  return AUTHOR_PROFILE_FEED_SUFFIXES.map((suffix) => `${clean}${suffix}`);
}

export function feedUrlMatchesProfilePrefix(feedUrl: string, profileUrl: string): boolean {
  try {
    const f = new URL(feedUrl);
    const p = new URL(profileUrl);
    const fHost = f.hostname.toLowerCase().replace(/^www\./, "");
    const pHost = p.hostname.toLowerCase().replace(/^www\./, "");
    if (fHost !== pHost) return false;
    const pPath = p.pathname.toLowerCase().replace(/\/+$/, "");
    const fPath = f.pathname.toLowerCase();
    if (pPath.length <= 1 || !fPath.startsWith(pPath)) return false;
    const suffix = fPath.slice(pPath.length);
    return !suffix || suffix.startsWith("/") || /^\.(?:rss|xml|atom|json|rss\.xml|atom\.xml)\/?$/.test(suffix);
  } catch {
    return false;
  }
}

/**
 * Layer 1 orchestrator:
 *   1. RSSHub Radar / standard RSSHub routes (HTTP `env.RSSHUB_BASE_URL` first, else serverless `env.RSSHUB_CONTAINER`).
 *   2. Native RSS / Atom / JSON Feed discovery from author profile HTML & standard profile feed
 *      suffixes (`<profileUrl>/rss`, `<profileUrl>/feed`, etc.).
 *   3. Personal-site `<link rel="alternate">` and common root feed paths (ONLY when `isPersonalSite` is true).
 *
 * Returns the requested bibliography plus feed avatar/bio/distinctAuthors.
 */
async function discoverAuthorViaLayer1FirstHit(
  input: Layer1AuthorDiscoveryInput,
  env?: RssHubEnv
): Promise<Layer1AuthorDiscoveryResult> {
  // Bibliography recall defaults to the persistence budget: a 30-item default cap on
  // author archive feeds is the exact-30 completion fingerprint Issue #12 forbids.
  // Lightweight discovery callers can still pass an explicit smaller maxArticles.
  const maxArticles = input.maxArticles ?? MAX_PERSISTED_AUTHOR_ARTICLES;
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

  let fallbackRssHubResult: Layer1AuthorDiscoveryResult | null = null;
  const mergeRssHubDiscovery = (result: Layer1AuthorDiscoveryResult): Layer1AuthorDiscoveryResult =>
    mergeLayer1AuthorDiscoveryResults(result, fallbackRssHubResult, maxArticles);

  // 1. RSSHub / RSSHub Radar (HTTP RSSHUB_BASE_URL priority, else serverless RSSHUB_CONTAINER)
  if (!input.skipRssHub && transport.kind !== "none") {
    let matchedRoute: string | null = null;
    let matchedRouteSourceUrl: string | null = null;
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

      const radarRouteMatches: Array<{ route: string; sourceUrl: string | null }> = [];
      if (radarRules) {
        const targetCandidates = [
          profileUrl,
          input.articleUrl,
          input.homepageUrl,
          ...(!input.isPersonalSite ? buildStandardAuthorProfileProbeCandidates(input.domain, input.authorName) : []),
          ...(input.sameAs || []),
        ].filter((u): u is string => Boolean(u));
        const seenRadarRoutes = new Set<string>();
        for (const target of targetCandidates) {
          const route = matchRssHubRadarRoute(radarRules, target);
          if (
            route &&
            !seenRadarRoutes.has(route) &&
            !(transport.kind === "container" && isRssHubContainerUnsupportedSocialRoute(route))
          ) {
            seenRadarRoutes.add(route);
            radarRouteMatches.push({ route, sourceUrl: target });
          }
        }
        matchedRoute = radarRouteMatches[0]?.route ?? null;
        matchedRouteSourceUrl = radarRouteMatches[0]?.sourceUrl ?? null;
      }
      const routeMatches: Array<{ route: string; sourceUrl: string | null }> = [];
      const seenRouteMatches = new Set<string>();
      const addRouteMatch = (route: string | null, sourceUrl: string | null) => {
        if (!route || seenRouteMatches.has(route)) return;
        if (transport.kind === "container" && isRssHubContainerUnsupportedSocialRoute(route)) return;
        seenRouteMatches.add(route);
        routeMatches.push({ route, sourceUrl });
      };
      for (const radarMatch of radarRouteMatches) {
        addRouteMatch(radarMatch.route, radarMatch.sourceUrl);
      }
      addRouteMatch(matchedRoute, matchedRouteSourceUrl);
      for (const standardMatch of buildStandardRssHubRouteMatches({
        domain: input.domain,
        handle: input.handle,
        profileUrl,
        sameAs: input.sameAs,
      })) {
        addRouteMatch(standardMatch.route, standardMatch.sourceUrl);
      }

      const rssHubResults: Layer1AuthorDiscoveryResult[] = [];
      for (const routeMatch of routeMatches) {
        let parsed: ParsedFeedDocument | null = null;
        let reportedFeedUrl: string | null = null;

        if (transport.kind === "http") {
          reportedFeedUrl = `${transport.baseUrl}${routeMatch.route}`;
          parsed = await fetchAndParseFeed(reportedFeedUrl, {
            maxArticles,
            authorName: input.authorName,
            isPersonalSite: input.isPersonalSite,
            allowPrivateInitialUrl: true,
          });
        } else {
          const parseBaseUrl =
            profileUrl || input.homepageUrl || input.articleUrl || `https://${input.domain}`;
          wokeContainerForColdRadar = false;
          parsed = await fetchAndParseRssHubContainerFeed(env, routeMatch.route, parseBaseUrl, {
            maxArticles,
            keepWarm: callerKeepsWarm,
            authorName: input.authorName,
            isPersonalSite: input.isPersonalSite,
          });
        }

        if (!parsed) continue;
        const filteredArticles = filterParsedFeedArticlesForTargetByline(parsed, parsed.articles, input).slice(0, maxArticles);
        if (filteredArticles.length === 0 && !parsed.avatarUrl && !parsed.bio) continue;
        const xTimelineRoute = isXTimelineRssHubRoute(routeMatch.route);
        const routeProfileUrl =
          profileUrl ||
          (routeMatch.sourceUrl && isAuthorScopedFeedUrl(routeMatch.sourceUrl, input.authorName)
            ? routeMatch.sourceUrl
            : null);
        rssHubResults.push({
          layer: "rsshub",
          feedUrl: xTimelineRoute ? null : reportedFeedUrl,
          discoveryFeedUrl: reportedFeedUrl,
          discoverySourceUrl: routeMatch.sourceUrl,
          discoveryRsshubRoute: routeMatch.route,
          discoveryRsshubRouteSourceUrl: routeMatch.sourceUrl,
          rsshubRoute: xTimelineRoute ? null : routeMatch.route,
          rsshubRouteSourceUrl: xTimelineRoute ? null : routeMatch.sourceUrl,
          profileUrl: routeProfileUrl,
          avatarUrl: parsed.avatarUrl,
          bio: parsed.bio,
          authorName: parsed.authorName,
          articles: filteredArticles,
          distinctAuthors: parsed.distinctAuthors,
        });
      }

      if (rssHubResults.length > 0) {
        const inputDomain = input.domain.trim().toLowerCase().replace(/^www\./, "");
        const resultSourceHost = (result: Layer1AuthorDiscoveryResult): string => {
          try {
            const sourceUrl = result.rsshubRouteSourceUrl || result.discoverySourceUrl;
            return sourceUrl
              ? new URL(sourceUrl).hostname.toLowerCase().replace(/^www\./, "")
              : "";
          } catch {
            return "";
          }
        };
        const articleResults = rssHubResults.filter((result) => result.articles.length > 0);
        const canonicalArticleResults = articleResults.filter((result) => Boolean(result.rsshubRoute));
        const canonicalMetadataResult = rssHubResults.find((result) => Boolean(result.rsshubRoute));
        const primary =
          canonicalArticleResults.find((result) => resultSourceHost(result) === inputDomain) ||
          canonicalArticleResults[0] ||
          canonicalMetadataResult ||
          articleResults[0] ||
          rssHubResults[0];
        const { articles: mergedArticles, append } = feedArticleCollector(maxArticles);
        const mergeArticlesFrom = (result: Layer1AuthorDiscoveryResult) => {
          for (const article of result.articles) {
            append({
              ...article,
              evidence_url: article.evidence_url || result.discoveryFeedUrl || result.feedUrl || null,
              evidence_source_url: article.evidence_source_url || result.discoverySourceUrl || result.rsshubRouteSourceUrl || null,
            });
          }
        };
        if (primary) mergeArticlesFrom(primary);
        for (const result of articleResults) {
          if (result !== primary) mergeArticlesFrom(result);
        }
        fallbackRssHubResult = {
          ...primary,
          articles: mergedArticles,
          distinctAuthors: Array.from(new Set(rssHubResults.flatMap((result) => result.distinctAuthors))),
          avatarUrl: primary.avatarUrl || rssHubResults.find((result) => result.avatarUrl)?.avatarUrl || null,
          bio: primary.bio || rssHubResults.find((result) => result.bio)?.bio || null,
          authorName: primary.authorName || rssHubResults.find((result) => result.authorName)?.authorName || null,
        };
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
    const parsed = await fetchAndParseFeed(feedCandidate, {
      maxArticles,
      authorName: input.authorName,
      isPersonalSite: input.isPersonalSite,
    });
    if (parsed) {
      const profileScopedFeedUrl = profileUrl ? feedUrlMatchesProfilePrefix(parsed.feedUrl, profileUrl) : false;
      if (
        !input.isPersonalSite &&
        (!(isAuthorScopedFeedUrl(parsed.feedUrl, input.authorName) || profileScopedFeedUrl) ||
          !isFeedAuthoredByTarget(parsed, input.authorName, { profileScopedFeedUrl }))
      ) {
        continue;
      }
      const resolvedProfileUrl = profileUrl || deriveProfileUrlFromAuthorFeedUrl(parsed.feedUrl);
      if (resolvedProfileUrl) input.onProfileUrlDiscovered?.(resolvedProfileUrl);
      const paginated = await paginateParsedFeed(parsed, {
        maxArticles,
        authorName: input.authorName,
        isPersonalSite: input.isPersonalSite,
      });
      return mergeRssHubDiscovery({
        layer: "native_rss",
        feedUrl: paginated.feedUrl,
        rsshubRoute: null,
        profileUrl: resolvedProfileUrl,
        avatarUrl: paginated.avatarUrl,
        bio: paginated.bio,
        authorName: paginated.authorName,
        articles: filterParsedFeedArticlesForTargetByline(paginated, paginated.articles, input).slice(0, maxArticles),
        distinctAuthors: paginated.distinctAuthors,
      });
    }
  }

  // 2d. Signal-driven standard author profile feed probing (<profileUrl>/feed/, <profileUrl>/rss, ...)
  if (profileUrl) {
    const profileCandidates = buildAuthorProfileFeedCandidates(profileUrl).filter(
      (u) => !seenCandidates.has(u)
    );
    if (profileCandidates.length > 0) {
      const winner = await raceFirstValidFeed(
        profileCandidates,
        {
          timeoutMs: PROFILE_PROBE_TIMEOUT_MS,
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        },
        (p) => {
          if (input.isPersonalSite) return true;
          const stillScoped =
            isAuthorScopedFeedUrl(p.feedUrl, input.authorName) ||
            feedUrlMatchesProfilePrefix(p.feedUrl, profileUrl!);
          return stillScoped &&
            isFeedAuthoredByTarget(p, input.authorName, {
              profileScopedFeedUrl: feedUrlMatchesProfilePrefix(p.feedUrl, profileUrl!),
            });
        }
      );
      if (winner) {
        input.onProfileUrlDiscovered?.(profileUrl);
        const paginated = await paginateParsedFeed(winner, {
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        });
        return mergeRssHubDiscovery({
          layer: "native_rss",
          feedUrl: paginated.feedUrl,
          rsshubRoute: null,
          profileUrl,
          avatarUrl: paginated.avatarUrl,
          bio: paginated.bio,
          authorName: paginated.authorName,
          articles: filterParsedFeedArticlesForTargetByline(paginated, paginated.articles, input).slice(0, maxArticles),
          distinctAuthors: paginated.distinctAuthors,
        });
      }
    }
  }

  // 2d-bis. Standard CMS author slug feed probing when profileUrl isn't known yet on multi-author sites
  //         (`/authors/<slug>/feed/`, `/author/<slug>/feed/`, `/author/<slug>/rss/`, `/profile/<slug>/rss`)
  if (!input.isPersonalSite && !profileUrl && input.authorName) {
    const cmsSlugCandidates = buildStandardCmsAuthorFeedCandidates(
      input.domain,
      input.authorName
    ).filter((u) => !seenCandidates.has(u));
    if (cmsSlugCandidates.length > 0) {
      const winner = await raceFirstValidFeed(
        cmsSlugCandidates,
        {
          timeoutMs: PROFILE_PROBE_TIMEOUT_MS,
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        },
        (p) =>
          isAuthorScopedFeedUrl(p.feedUrl, input.authorName) &&
          isFeedAuthoredByTarget(p, input.authorName)
      );
      if (winner) {
        const derivedProfileUrl = deriveProfileUrlFromAuthorFeedUrl(winner.feedUrl);
        if (derivedProfileUrl) input.onProfileUrlDiscovered?.(derivedProfileUrl);
        const paginated = await paginateParsedFeed(winner, {
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        });
        return mergeRssHubDiscovery({
          layer: "native_rss",
          feedUrl: paginated.feedUrl,
          rsshubRoute: null,
          profileUrl: derivedProfileUrl,
          avatarUrl: paginated.avatarUrl,
          bio: paginated.bio,
          authorName: paginated.authorName,
          articles: filterParsedFeedArticlesForTargetByline(paginated, paginated.articles, input).slice(0, maxArticles),
          distinctAuthors: paginated.distinctAuthors,
        });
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
      const winner = await raceFirstValidFeed(
        rootCandidates,
        {
          timeoutMs: PROFILE_PROBE_TIMEOUT_MS,
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        },
        () => true
      );
      if (winner) {
        const paginated = await paginateParsedFeed(winner, {
          maxArticles,
          authorName: input.authorName,
          isPersonalSite: input.isPersonalSite,
        });
        return mergeRssHubDiscovery({
          layer: "native_rss",
          feedUrl: paginated.feedUrl,
          rsshubRoute: null,
          profileUrl,
          avatarUrl: paginated.avatarUrl,
          bio: paginated.bio,
          authorName: paginated.authorName,
          articles: filterParsedFeedArticlesForTargetByline(paginated, paginated.articles, input).slice(0, maxArticles),
          distinctAuthors: paginated.distinctAuthors,
        });
      }
    }
  }

  if (fallbackRssHubResult) {
    return fallbackRssHubResult;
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


interface VerifiedIdentityFeedCandidate {
  sourceUrl: string;
  feedUrl: string;
  verifiedIdentityScoped: boolean;
}

const MAX_IDENTITY_FEED_SOURCES = 8;
const IDENTITY_SOURCE_CONCURRENCY = 3;

function normalizeLayer1SourceKey(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.hash = "";
    parsed.hostname = parsed.hostname.toLowerCase();
    return parsed.toString().replace(/\/+$/, "");
  } catch {
    return null;
  }
}

function isNonArticlePlatformIdentityUrl(url: string): boolean {
  try {
    const host = new URL(url).hostname.toLowerCase().replace(/^www\./, "");
    return (
      host === "x.com" ||
      host === "twitter.com" ||
      host === "wikidata.org" ||
      host.endsWith(".wikipedia.org") ||
      host === "github.com" ||
      host === "youtube.com" ||
      host === "www.youtube.com"
    );
  } catch {
    return true;
  }
}

function buildVerifiedIdentityFeedCandidates(sourceUrl: string): VerifiedIdentityFeedCandidate[] {
  const cleanSource = normalizeLayer1SourceKey(sourceUrl);
  if (!cleanSource || isNonArticlePlatformIdentityUrl(cleanSource)) return [];
  let parsed: URL;
  try {
    parsed = new URL(cleanSource);
  } catch {
    return [];
  }
  const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
  const segments = parsed.pathname.split("/").filter(Boolean);
  const candidates: VerifiedIdentityFeedCandidate[] = [];
  const add = (feedUrl: string, verifiedIdentityScoped: boolean) => {
    if (!candidates.some((candidate) => candidate.feedUrl === feedUrl)) {
      candidates.push({ sourceUrl: cleanSource, feedUrl, verifiedIdentityScoped });
    }
  };

  if (host === "medium.com" && segments[0]?.startsWith("@") && segments[0].length > 1) {
    add(`https://medium.com/feed/${segments[0]}`, true);
    return candidates;
  }

  if (host.endsWith(".substack.com") && segments.length === 0) {
    add(`${parsed.origin}/feed`, true);
    return candidates;
  }

  if (segments.length === 0) {
    // A bare homepage feed still needs normal channel/entry ownership evidence. Unlike a
    // platform account-derived feed, the homepage URL alone does not prove every item is by
    // the target author when a multi-author CMS omits per-entry bylines.
    add(`${parsed.origin}/feed`, false);
    add(`${parsed.origin}/rss.xml`, false);
    return candidates;
  }

  // A verified author-profile page is a source-specific discovery input, not proof by itself:
  // these conventional suffixes still must parse as feeds and pass authorship validation.
  for (const suffix of ["/feed", "/rss", "/rss.xml"]) {
    add(`${cleanSource}${suffix}`, false);
  }
  return candidates.slice(0, 3);
}

function feedHasExplicitAuthorEvidence(parsed: ParsedFeedDocument): boolean {
  return (
    (parsed.authorEvidenceGroups || []).some((group) => group.some((name) => Boolean(name?.trim()))) ||
    (parsed.authorEvidenceNames || []).some((name) => Boolean(name?.trim()))
  );
}


async function resolveSubstackPublicationHomepage(sourceUrl: string): Promise<string | null> {
  let parsed: URL;
  try {
    parsed = new URL(sourceUrl);
  } catch {
    return null;
  }
  const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
  if (host !== "substack.com") return null;
  const segments = parsed.pathname.split("/").filter(Boolean);
  const isHandleProfile = segments.length === 1 && segments[0]?.startsWith("@");
  const isNumericProfile = segments.length === 2 && segments[0] === "profile" && /^\d{1,20}$/.test(segments[1] || "");
  if (!isHandleProfile && !isNumericProfile) return null;
  if (!validateSafePublicHttpUrl(sourceUrl)) return null;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), PROFILE_PROBE_TIMEOUT_MS);
  try {
    const response = await authorFetch(sourceUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: { "User-Agent": USER_AGENT, Accept: "text/html;q=0.9,*/*;q=0.1" },
    });
    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      return null;
    }
    const html = (await response.text()).slice(0, 300_000);
    const { document } = parseHTML(html);
    for (const anchor of Array.from(document.querySelectorAll("a[href]"))) {
      const href = anchor.getAttribute("href") || "";
      if (!href.includes("profile_chips")) continue;
      const resolved = resolveHttpUrl(href, response.url || sourceUrl);
      if (!resolved || !validateSafePublicHttpUrl(resolved)) continue;
      try {
        const publication = new URL(resolved);
        publication.hash = "";
        publication.search = "";
        return publication.origin;
      } catch {
        // Continue scanning other publication links.
      }
    }
  } catch {
    // Substack profile resolution is best-effort; transport failure is not negative evidence.
  } finally {
    clearTimeout(timer);
  }
  return null;
}

async function discoverVerifiedIdentitySourceFeed(
  sourceUrl: string,
  input: Layer1AuthorDiscoveryInput,
  maxArticles: number
): Promise<{ result: Layer1AuthorDiscoveryResult; candidate: VerifiedIdentityFeedCandidate } | null> {
  const substackPublicationUrl = await resolveSubstackPublicationHomepage(sourceUrl);
  const feedDiscoveryUrl = substackPublicationUrl || sourceUrl;
  const candidates = buildVerifiedIdentityFeedCandidates(feedDiscoveryUrl).map((candidate) => ({
    ...candidate,
    sourceUrl,
    verifiedIdentityScoped: candidate.verifiedIdentityScoped || substackPublicationUrl !== null,
  }));
  if (candidates.length === 0) return null;
  const candidateByFeedUrl = new Map(candidates.map((candidate) => [candidate.feedUrl, candidate]));
  let winnerCandidate: VerifiedIdentityFeedCandidate | null = null;
  const winner = await raceFirstValidFeed(
    candidates.map((candidate) => candidate.feedUrl),
    {
      timeoutMs: PROFILE_PROBE_TIMEOUT_MS,
      maxArticles,
      authorName: input.authorName,
      isPersonalSite: input.isPersonalSite,
    },
    (parsed, requestedUrl) => {
      const candidate = candidateByFeedUrl.get(requestedUrl) || candidates[0];
      const source = candidate?.sourceUrl || sourceUrl;
      const profileScoped = feedUrlMatchesProfilePrefix(parsed.feedUrl, source);
      const authorScoped = isAuthorScopedFeedUrl(parsed.feedUrl, input.authorName);
      const verifiedScoped = candidate?.verifiedIdentityScoped === true;
      if (!input.isPersonalSite && !profileScoped && !authorScoped && !verifiedScoped) return false;
      const authored = isFeedAuthoredByTarget(parsed, input.authorName, {
        profileScopedFeedUrl: profileScoped || authorScoped || verifiedScoped,
      });
      const valid = authored || (verifiedScoped && !feedHasExplicitAuthorEvidence(parsed));
      if (valid) winnerCandidate = candidate;
      // A feed URL derived directly from a verified identity account is positive source evidence
      // even when single-author newsletters omit per-item bylines. Explicit conflicting bylines
      // still fail through isFeedAuthoredByTarget above and are never overridden here.
      return valid;
    }
  );
  if (!winner) return null;
  const candidate = winnerCandidate || candidates[0];
  const paginated = await paginateParsedFeed(winner, {
    maxArticles,
    authorName: input.authorName,
    isPersonalSite: input.isPersonalSite,
  });
  return {
    candidate,
    result: {
      layer: "native_rss",
      feedUrl: paginated.feedUrl,
      rsshubRoute: null,
      profileUrl: candidate.sourceUrl,
      avatarUrl: paginated.avatarUrl,
      bio: paginated.bio,
      authorName: paginated.authorName,
      articles: filterParsedFeedArticlesForTargetByline(paginated, paginated.articles, input).slice(0, maxArticles),
      distinctAuthors: paginated.distinctAuthors,
    },
  };
}

function normalizeLayer1ArticleDedupeKey(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    parsed.hash = "";
    parsed.hostname = parsed.hostname.toLowerCase().replace(/^www\./, "");
    for (const key of Array.from(parsed.searchParams.keys())) {
      const lower = key.toLowerCase();
      if (lower.startsWith("utm_") || ["fbclid", "gclid", "mc_cid", "mc_eid", "ref", "ref_src", "source", "spm"].includes(lower)) {
        parsed.searchParams.delete(key);
      }
    }
    return parsed.toString().replace(/\/+$/, "").toLowerCase();
  } catch {
    return rawUrl.trim().replace(/\/+$/, "").toLowerCase();
  }
}

function hostOfUrl(rawUrl: string | null | undefined): string {
  if (!rawUrl) return "";
  try {
    return new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return "";
  }
}

function isXTimelineDiscovery(result: Layer1AuthorDiscoveryResult): boolean {
  const route = result.rsshubRoute || result.discoveryRsshubRoute || "";
  const feed = result.feedUrl || result.discoveryFeedUrl || "";
  return route.startsWith("/twitter/user/") || feed.includes("/twitter/user/");
}

function layer1PrimaryScore(result: Layer1AuthorDiscoveryResult, input: Layer1AuthorDiscoveryInput): number {
  if (result.layer === "none") return 100;
  if (isXTimelineDiscovery(result)) return 90;
  const inputHost = input.domain.trim().toLowerCase().replace(/^www\./, "");
  const feedHost = hostOfUrl(result.feedUrl);
  const profileHost = hostOfUrl(result.profileUrl || input.profileUrl);
  const sourceHost = hostOfUrl(result.rsshubRouteSourceUrl);
  if (result.layer === "native_rss") {
    if ((inputHost && feedHost === inputHost) || (profileHost && feedHost === profileHost)) return 0;
    if (feedHost === "medium.com" || feedHost.endsWith(".substack.com")) return 15;
    return 5;
  }
  if (sourceHost && inputHost && sourceHost === inputHost) return 10;
  if (feedHost === "medium.com" || feedHost.endsWith(".substack.com")) return 20;
  return 30;
}

function isXTimelineSourceFeed(sourceFeed: Layer1AuthorSourceFeed): boolean {
  const route = sourceFeed.rsshubRoute || "";
  const feed = sourceFeed.feedUrl || "";
  return route.startsWith("/twitter/user/") || feed.includes("/twitter/user/");
}

function layer1SourceFeedForResult(
  result: Layer1AuthorDiscoveryResult,
  fallbackSourceUrl?: string | null
): Layer1AuthorSourceFeed | null {
  if (isXTimelineDiscovery(result)) return null;
  if (result.layer === "none" || (!result.feedUrl && !result.rsshubRoute && !result.discoveryRsshubRoute)) return null;
  return {
    layer: result.layer,
    sourceUrl: fallbackSourceUrl || result.rsshubRouteSourceUrl || result.profileUrl || null,
    feedUrl: result.feedUrl,
    rsshubRoute: result.rsshubRoute || result.discoveryRsshubRoute || null,
    rsshubRouteSourceUrl: result.rsshubRouteSourceUrl || result.discoveryRsshubRouteSourceUrl || result.discoverySourceUrl || null,
  };
}

function mergeLayer1DiscoveryResults(
  firstHit: Layer1AuthorDiscoveryResult,
  supplemental: Array<{ result: Layer1AuthorDiscoveryResult; candidate: VerifiedIdentityFeedCandidate }>,
  input: Layer1AuthorDiscoveryInput,
  maxArticles: number
): Layer1AuthorDiscoveryResult {
  const entries: Array<{ result: Layer1AuthorDiscoveryResult; sourceUrl: string | null; order: number }> = [
    {
      result: firstHit,
      sourceUrl:
        firstHit.rsshubRouteSourceUrl ||
        firstHit.discoveryRsshubRouteSourceUrl ||
        firstHit.discoverySourceUrl ||
        firstHit.profileUrl ||
        input.profileUrl ||
        (input.isPersonalSite ? input.homepageUrl || null : null),
      order: 0,
    },
    ...supplemental.map((item, index) => ({
      result: item.result,
      sourceUrl: item.candidate.sourceUrl,
      order: index + 1,
    })),
  ].filter((entry) => entry.result.layer !== "none" || entry.result.articles.length > 0);
  if (entries.length === 0) return { ...firstHit, sourceFeeds: [] };

  const primaryEntry = [...entries].sort((a, b) => {
    const scoreDiff = layer1PrimaryScore(a.result, input) - layer1PrimaryScore(b.result, input);
    return scoreDiff !== 0 ? scoreDiff : a.order - b.order;
  })[0];
  const orderedEntries = [primaryEntry, ...entries.filter((entry) => entry !== primaryEntry)];

  const { articles: mergedArticles, append } = feedArticleCollector(maxArticles, normalizeLayer1ArticleDedupeKey);
  const articleIndexes = orderedEntries.map(() => 0);
  // Keep round-robin admission. After the last slot is taken, finish the
  // already downloaded rows so a later source can still supply a byline.
  let progressed: boolean;
  do {
    progressed = false;
    for (let i = 0; i < orderedEntries.length; i += 1) {
      const articles = orderedEntries[i].result.articles;
      while (articleIndexes[i] < articles.length) {
        if (!append(articles[articleIndexes[i]++])) continue;
        progressed = true;
        break;
      }
    }
  } while (progressed);

  const sourceFeeds: Layer1AuthorSourceFeed[] = [];
  const seenSourceFeeds = new Set<string>();
  for (const entry of orderedEntries) {
    const sourceFeed = layer1SourceFeedForResult(entry.result, entry.sourceUrl);
    if (!sourceFeed) continue;
    const key = `${sourceFeed.layer}:${sourceFeed.feedUrl || ""}:${sourceFeed.rsshubRoute || ""}`.toLowerCase();
    if (seenSourceFeeds.has(key)) continue;
    seenSourceFeeds.add(key);
    sourceFeeds.push(sourceFeed);
  }

  const firstNonNull = <T>(picker: (result: Layer1AuthorDiscoveryResult) => T | null): T | null => {
    for (const entry of orderedEntries) {
      const value = picker(entry.result);
      if (value) return value;
    }
    return null;
  };
  const distinctAuthors = Array.from(new Set(orderedEntries.flatMap((entry) => entry.result.distinctAuthors)));

  return {
    layer: primaryEntry.result.layer,
    feedUrl: primaryEntry.result.feedUrl,
    rsshubRoute: primaryEntry.result.rsshubRoute,
    rsshubRouteSourceUrl: primaryEntry.result.rsshubRouteSourceUrl || null,
    profileUrl: firstHit.profileUrl || input.profileUrl || firstNonNull((result) => result.profileUrl),
    avatarUrl: firstNonNull((result) => result.avatarUrl),
    bio: firstNonNull((result) => result.bio),
    authorName: firstNonNull((result) => result.authorName),
    articles: mergedArticles,
    distinctAuthors,
    sourceFeeds,
  };
}

/**
 * Multi-source Layer 1 facade. The legacy first-hit resolver remains useful for publisher/RSSHub
 * discovery, but verified identity sources must not suppress each other: a social timeline,
 * newsletter feed, Medium feed, and publisher author feed are independent evidence channels.
 * This facade harvests those sources independently, then selects a non-social canonical primary
 * feed while merging every validated work into one bibliography candidate set.
 */
export async function discoverAuthorViaLayer1(
  input: Layer1AuthorDiscoveryInput,
  env?: RssHubEnv
): Promise<Layer1AuthorDiscoveryResult> {
  const maxArticles = input.maxArticles ?? MAX_PERSISTED_AUTHOR_ARTICLES;
  const firstHit = await discoverAuthorViaLayer1FirstHit(input, env);

  const rawSources = [
    input.profileUrl,
    firstHit.profileUrl,
    ...(input.isPersonalSite ? [input.homepageUrl] : []),
    ...(input.sameAs || []),
  ];
  const sourceUrls: string[] = [];
  const seenSources = new Set<string>();
  for (const rawSource of rawSources) {
    const key = normalizeLayer1SourceKey(rawSource);
    if (!key || seenSources.has(key)) continue;
    seenSources.add(key);
    sourceUrls.push(key);
    if (sourceUrls.length >= MAX_IDENTITY_FEED_SOURCES) break;
  }

  const supplemental: Array<{ result: Layer1AuthorDiscoveryResult; candidate: VerifiedIdentityFeedCandidate }> = [];
  for (let index = 0; index < sourceUrls.length; index += IDENTITY_SOURCE_CONCURRENCY) {
    const wave = sourceUrls.slice(index, index + IDENTITY_SOURCE_CONCURRENCY);
    const settled = await Promise.all(
      wave.map(async (sourceUrl) => {
        if (
          firstHit.layer === "native_rss" &&
          firstHit.feedUrl &&
          feedUrlMatchesProfilePrefix(firstHit.feedUrl, sourceUrl)
        ) {
          return null;
        }
        return discoverVerifiedIdentitySourceFeed(sourceUrl, input, maxArticles);
      })
    );
    for (const item of settled) {
      if (!item) continue;
      const duplicate = item.result.feedUrl && [...supplemental, { result: firstHit }].some((existing) =>
        normalizeLayer1SourceKey(existing.result.feedUrl) === normalizeLayer1SourceKey(item.result.feedUrl)
      );
      if (!duplicate) supplemental.push(item);
    }
  }

  return mergeLayer1DiscoveryResults(firstHit, supplemental, input, maxArticles);
}
