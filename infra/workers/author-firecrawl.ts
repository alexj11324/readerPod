/**
 * Author Registry V2 — Layer 2: Firecrawl Cloud Unified Acquisition Provider
 *
 * Fallback ONLY when Layer 1 (RSSHub / RSSHub Radar / Native RSS) is unsupported or
 * returns insufficient data (missing avatar OR fewer than 3 real articles).
 *
 * Strict compliance invariants (ADR-0020 & AGENTS.md D9):
 *   - Exclusively Firecrawl Cloud via:
 *     (a) Primary: Cloudflare AI Gateway Custom Provider BYOK (`CF_AIG_TOKEN` + `CF_AIG_FIRECRAWL_PROVIDER`,
 *         e.g. `https://gateway.ai.cloudflare.com/v1/{accountId}/{gatewayId}/custom-firecrawl/v1/{endpoint}`
 *         with `cf-aig-authorization` and NO `Authorization` header so AI Gateway injects the BYOK key).
 *     (b) Fallback: Direct Firecrawl Cloud (`https://api.firecrawl.dev/v1/{endpoint}`) authenticated
 *         via `Authorization: Bearer <env.FIRECRAWL_API_KEY>`.
 *   - ZERO Exa API calls, ZERO Firecrawl Local calls, ZERO per-publisher API clients,
 *     ZERO hand-rolled site scrapers, ZERO hardcoded editorial publication lists.
 *   - Fails closed gracefully when neither AI Gateway BYOK nor `FIRECRAWL_API_KEY` is configured
 *     (zero fetch calls, zero thrown exceptions).
 */

export const FIRECRAWL_CLOUD_BASE_URL = "https://api.firecrawl.dev/v1" as const;
export const DEFAULT_CF_AIG_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace" as const;
export const DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway" as const;

export type FirecrawlEndpointName =
  | "search"
  | "scrape"
  | "map"
  | "batch_scrape"
  | "crawl"
  | "monitor";

export type FirecrawlTransportMode = "cf_ai_gateway_byok" | "direct" | "unconfigured";

export interface FirecrawlResolvedTransport {
  mode: FirecrawlTransportMode;
  baseUrl: string;
  headers: Record<string, string>;
  providerSlug?: string;
}

export interface FirecrawlEnv {
  CF_AIG_FIRECRAWL_PROVIDER?: string;
  CF_AIG_TOKEN?: string;
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_BYOK_ALIAS?: string;
  FIRECRAWL_API_KEY?: string;
}

export interface FirecrawlAuthorArticle {
  title: string;
  url: string;
  published_at: string | null;
  summary: string | null;
  source_name: string | null;
  cover_image_url: string | null;
  author_name?: string | null;
}

export interface FirecrawlSearchOptions {
  query: string;
  limit?: number;
  domains?: string[];
  tbs?: string;
  categories?: Array<"web" | "news" | "images" | "github" | "research">;
  scrapeOptions?: {
    formats?: string[];
    onlyMainContent?: boolean;
  };
  timeoutMs?: number;
}

export interface FirecrawlSearchResultItem {
  title: string;
  url: string;
  description: string | null;
  publishedAt: string | null;
  imageUrl: string | null;
  author: string | null;
  category?: string;
  markdown?: string | null;
}

export interface FirecrawlSearchResponse {
  ok: boolean;
  results: FirecrawlSearchResultItem[];
  images: Array<{ title: string; imageUrl: string; url: string }>;
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlScrapeAuthorResult {
  ok: boolean;
  url: string;
  display_name: string | null;
  bio: string | null;
  avatar_url: string | null;
  feed_url: string | null;
  same_as: string[];
  articles: FirecrawlAuthorArticle[];
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlMapOptions {
  search?: string;
  limit?: number;
  includeSubdomains?: boolean;
  timeoutMs?: number;
}

export interface FirecrawlMapResponse {
  ok: boolean;
  links: string[];
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlBatchScrapeOptions {
  authorName?: string | null;
  maxPollAttempts?: number;
  pollIntervalMs?: number;
  timeoutMs?: number;
}

export interface FirecrawlBatchScrapeResponse {
  ok: boolean;
  jobId?: string;
  pages: FirecrawlScrapeAuthorResult[];
  articles: FirecrawlAuthorArticle[];
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlCrawlOptions {
  authorName?: string | null;
  limit?: number;
  maxDepth?: number;
  includePaths?: string[];
  excludePaths?: string[];
  maxPollAttempts?: number;
  pollIntervalMs?: number;
  timeoutMs?: number;
}

export interface FirecrawlCrawlResponse {
  ok: boolean;
  jobId?: string;
  pages: FirecrawlScrapeAuthorResult[];
  articles: FirecrawlAuthorArticle[];
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlMonitorRequestPayload {
  url: string;
  formats: ["markdown", "changeTracking"];
  changeTrackingOptions: {
    modes: Array<"git-diff" | "json">;
    schema: Record<string, unknown>;
    tag: string;
    prompt: string;
  };
}

export interface FirecrawlAuthorEnrichmentInput {
  authorName: string;
  domain: string;
  isPersonalSite: boolean;
  articleUrl?: string | null;
  profileUrl?: string | null;
  handle?: string | null;
  existingAvatarUrl?: string | null;
  existingArticlesCount?: number;
  maxArticles?: number;
}

export interface FirecrawlAuthorEnrichmentResult {
  usedFirecrawl: boolean;
  endpointsUsed: FirecrawlEndpointName[];
  displayName: string | null;
  bio: string | null;
  avatarUrl: string | null;
  avatarSource: "firecrawl_scrape" | "firecrawl_search" | null;
  feedUrl: string | null;
  profileUrl: string | null;
  sameAs: string[];
  articles: FirecrawlAuthorArticle[];
  monitorPayload: FirecrawlMonitorRequestPayload | null;
  errors: string[];
}

export const AUTHOR_PROFILE_JSON_SCHEMA: Record<string, unknown> = {
  type: "object",
  properties: {
    display_name: {
      type: "string",
      description: "Full display name of the individual human author or writer.",
    },
    bio: {
      type: "string",
      description: "Concise author biography (1-3 sentences) from this page.",
    },
    avatar_url: {
      type: "string",
      description:
        "Direct absolute HTTPS URL of the author's personal headshot/portrait photo (never a publication brand logo).",
    },
    feed_url: {
      type: "string",
      description: "Direct author-scoped RSS, Atom, or JSON Feed URL if present on this page.",
    },
    same_as: {
      type: "array",
      items: { type: "string" },
      description:
        "Verified external identity URLs for this author (personal website, Wikipedia, X/Twitter, GitHub, Mastodon, LinkedIn).",
    },
    articles: {
      type: "array",
      description: "Published articles, essays, or columns written by this specific author listed on this page.",
      items: {
        type: "object",
        properties: {
          title: { type: "string" },
          url: { type: "string" },
          published_at: { type: "string" },
          summary: { type: "string" },
          cover_image_url: { type: "string" },
          author_name: { type: "string" },
        },
        required: ["title", "url"],
      },
    },
  },
};

const DEFAULT_TIMEOUT_MS = 10_000;
const PROFILE_SCRAPE_TIMEOUT_MS = 16_000;
const MAX_BATCH_ARCHIVE_URLS = 5;
const MAX_ENRICHED_ARTICLES = 30;
const PROFILE_URL_SEGMENT_RE =
  /\/(?:profile|profiles|author|authors|writer|writers|contributor|contributors|columnist|columnists|staff|people|journalist|journalists|by|user|users)\/[^/?#]+/i;
const NON_ARTICLE_DIRECTORY_PATH_RE =
  /(?:^|\/)(?:profile|profiles|author|authors|writer|writers|contributor|contributors|index\/contributors|topics?|tags?|category|categories|section|sections|search|about|contact|subscribe)(?:\/|$)/i;
const CONTRIBUTOR_DIRECTORY_TITLE_RE = /\|\s*contributors?\b|\bcontributors?\s+index\b/i;
const ARCHIVE_PAGINATION_RE =
  /(?:[?&]page=\d+|\/page\/\d+|\/archive\/?|\/writing\/?|\/essays\/?|\/articles\/?|\/posts\/?)/i;

function escapeRegExp(raw: string): string {
  return raw.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function isBookReviewAboutAuthor(title: string, authorName: string): boolean {
  const cleanTitle = title.trim();
  const cleanAuthor = authorName.trim();
  if (!cleanTitle || !cleanAuthor || cleanAuthor.length < 3) return false;
  const escaped = escapeRegExp(cleanAuthor);
  const byReviewRe = new RegExp(`\\bby\\s+${escaped}\\b[^\\n]{0,28}\\breview\\b`, "i");
  const reviewByRe = new RegExp(`\\breview\\b[^\\n]{0,40}\\bby\\s+${escaped}\\b`, "i");
  return byReviewRe.test(cleanTitle) || reviewByRe.test(cleanTitle);
}

/**
 * Resolves Firecrawl Cloud transport with strict BYOK-first priority:
 *   1. Cloudflare AI Gateway Custom Provider BYOK when BOTH `CF_AIG_TOKEN` and
 *      `CF_AIG_FIRECRAWL_PROVIDER` are set — omits `Authorization` header so AI Gateway
 *      injects the stored BYOK Firecrawl key automatically.
 *   2. Direct Firecrawl Cloud (`https://api.firecrawl.dev/v1`) when `FIRECRAWL_API_KEY` is set.
 *   3. Unconfigured (fail-closed, zero outbound calls).
 */
export function resolveFirecrawlTransport(env?: FirecrawlEnv): FirecrawlResolvedTransport {
  const aigToken = (env?.CF_AIG_TOKEN || "").trim();
  const providerSlug = (env?.CF_AIG_FIRECRAWL_PROVIDER || "")
    .trim()
    .replace(/^\/+|\/+$/g, "");

  if (aigToken && providerSlug) {
    const accountId = (
      env?.CF_ACCOUNT_ID ||
      env?.CF_AI_GATEWAY_ACCOUNT_ID ||
      DEFAULT_CF_AIG_ACCOUNT_ID
    ).trim();
    const gatewayId = (
      env?.CF_AIG_GATEWAY_ID ||
      env?.CF_AI_GATEWAY_ID ||
      DEFAULT_CF_AIG_GATEWAY_ID
    ).trim();
    const byokAlias = (env?.CF_AIG_BYOK_ALIAS || "").trim();
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      Accept: "application/json",
      "cf-aig-authorization": `Bearer ${aigToken}`,
    };
    if (byokAlias) {
      headers["cf-aig-byok-alias"] = byokAlias;
    }
    return {
      mode: "cf_ai_gateway_byok",
      baseUrl: `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/${providerSlug}/v1`,
      headers,
      providerSlug,
    };
  }

  const directKey = (env?.FIRECRAWL_API_KEY || "").trim();
  if (directKey) {
    return {
      mode: "direct",
      baseUrl: FIRECRAWL_CLOUD_BASE_URL,
      headers: {
        Authorization: `Bearer ${directKey}`,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
    };
  }

  return {
    mode: "unconfigured",
    baseUrl: "",
    headers: {},
  };
}

export function isFirecrawlConfigured(env?: FirecrawlEnv): boolean {
  return resolveFirecrawlTransport(env).mode !== "unconfigured";
}

function sanitizeHttpUrl(raw: unknown, baseUrl?: string): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || /^(?:data|javascript|vbscript):/i.test(trimmed)) return null;
  try {
    const parsed = baseUrl ? new URL(trimmed, baseUrl) : new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.hash = "";
    return parsed.toString();
  } catch {
    return null;
  }
}

function sanitizeText(raw: unknown, maxLen: number): string | null {
  if (typeof raw !== "string") return null;
  const cleaned = raw.replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  return cleaned.length > maxLen ? `${cleaned.slice(0, maxLen - 3).trimEnd()}...` : cleaned;
}

function normalizeIsoDate(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const ts = Date.parse(trimmed);
  return Number.isFinite(ts) ? new Date(ts).toISOString() : null;
}

function extractDomainFromUrl(rawUrl: string): string | null {
  try {
    return new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return null;
  }
}

const TRACKING_OR_ICON_URL_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|favicon|apple-touch-icon|site-icon|mstile|mask-icon|-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:\?.*)?$|\.(?:ico|svg)(?:[?#].*)?$)/i;

const AVATAR_LOGO_URL_RE =
  /(?:\/(?:logos?|favicons?|icons?|brand-assets?|sprites?)\/|(?:^|\/)(?:[a-z0-9_-]*[-_.])?(?:logo|wordmark|favicon|site-icon|brand-mark|default-avatar|placeholder)(?:[-_.][a-z0-9@]+)*\.[a-z0-9]{2,5}(?:[?#].*)?$)/i;

function sanitizeEditorialImageUrl(
  raw: unknown,
  baseUrl?: string,
  strictAvatar = false
): string | null {
  const url = sanitizeHttpUrl(raw, baseUrl);
  if (!url) return null;
  if (TRACKING_OR_ICON_URL_RE.test(url)) return null;
  if (strictAvatar && AVATAR_LOGO_URL_RE.test(url)) return null;
  return url;
}

function normalizeFirecrawlArticleList(
  rawArticles: unknown,
  baseUrl: string,
  fallbackSourceName: string | null,
  limit = MAX_ENRICHED_ARTICLES
): FirecrawlAuthorArticle[] {
  if (!Array.isArray(rawArticles)) return [];
  const out: FirecrawlAuthorArticle[] = [];
  const seenUrls = new Set<string>();

  for (const item of rawArticles) {
    if (out.length >= limit) break;
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    const title = sanitizeText(obj.title, 200);
    const url = sanitizeHttpUrl(obj.url, baseUrl);
    if (!title || !url) continue;
    const urlKey = url.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(urlKey)) continue;
    seenUrls.add(urlKey);

    out.push({
      title,
      url,
      published_at: normalizeIsoDate(obj.published_at ?? obj.publishedDate ?? obj.date),
      summary: sanitizeText(obj.summary ?? obj.description, 320),
      source_name:
        sanitizeText(obj.source_name, 100) ||
        extractDomainFromUrl(url) ||
        fallbackSourceName,
      cover_image_url: sanitizeEditorialImageUrl(
        obj.cover_image_url ?? obj.image ?? obj.imageUrl,
        url,
        false
      ),
      author_name: sanitizeText(obj.author_name ?? obj.author, 100),
    });
  }
  return out;
}

function parseScrapeDataObject(
  dataObj: Record<string, unknown> | null | undefined,
  fallbackUrl: string
): FirecrawlScrapeAuthorResult {
  const metadata = (dataObj?.metadata || {}) as Record<string, unknown>;
  const resolvedUrl =
    sanitizeHttpUrl(metadata.sourceURL ?? metadata.url ?? dataObj?.url) || fallbackUrl;
  const jsonBlock = (dataObj?.json ?? dataObj?.extract ?? {}) as Record<string, unknown>;

  const displayName = sanitizeText(jsonBlock.display_name ?? jsonBlock.name, 120);
  const bio = sanitizeText(jsonBlock.bio ?? jsonBlock.description ?? metadata.description, 500);
  const avatarUrl = sanitizeEditorialImageUrl(
    jsonBlock.avatar_url ?? jsonBlock.avatarUrl,
    resolvedUrl,
    true
  );
  const feedUrl = sanitizeHttpUrl(jsonBlock.feed_url ?? jsonBlock.feedUrl, resolvedUrl);

  const sameAsSet = new Set<string>();
  if (Array.isArray(jsonBlock.same_as)) {
    for (const candidate of jsonBlock.same_as) {
      const clean = sanitizeHttpUrl(candidate, resolvedUrl);
      if (clean) sameAsSet.add(clean);
    }
  }

  const articles = normalizeFirecrawlArticleList(
    jsonBlock.articles,
    resolvedUrl,
    extractDomainFromUrl(resolvedUrl)
  );

  return {
    ok: true,
    url: resolvedUrl,
    display_name: displayName,
    bio,
    avatar_url: avatarUrl,
    feed_url: feedUrl,
    same_as: Array.from(sameAsSet).slice(0, 20),
    articles,
  };
}

async function firecrawlFetchJson(
  transport: FirecrawlResolvedTransport,
  path: string,
  options: { method?: "GET" | "POST"; body?: Record<string, unknown>; timeoutMs?: number } = {}
): Promise<{ ok: boolean; status: number; data: Record<string, unknown> | null; error?: string }> {
  if (transport.mode === "unconfigured" || !transport.baseUrl) {
    return { ok: false, status: 0, data: null, error: "unconfigured" };
  }
  const controller = new AbortController();
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  const url = `${transport.baseUrl}${path.startsWith("/") ? path : `/${path}`}`;

  try {
    const resp = await fetch(url, {
      method: options.method ?? "POST",
      signal: controller.signal,
      headers: transport.headers,
      ...(options.body !== undefined ? { body: JSON.stringify(options.body) } : {}),
    });
    if (!resp.ok) {
      const errText = await resp.text().catch(() => "");
      return {
        ok: false,
        status: resp.status,
        data: null,
        error: errText.slice(0, 240) || `HTTP ${resp.status}`,
      };
    }
    const json = (await resp.json().catch(() => null)) as Record<string, unknown> | null;
    if (!json || typeof json !== "object") {
      return { ok: false, status: resp.status, data: null, error: "invalid_json_response" };
    }
    return { ok: true, status: resp.status, data: json };
  } catch (err) {
    return {
      ok: false,
      status: 0,
      data: null,
      error: err instanceof Error ? err.message.slice(0, 200) : String(err),
    };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * 1. Firecrawl Cloud `/v1/search` — supports domain filtering, time filtering (`tbs`),
 *    news/image categories, and optional inline `scrapeOptions`.
 */
export async function firecrawlSearch(
  env: FirecrawlEnv | undefined,
  options: FirecrawlSearchOptions
): Promise<FirecrawlSearchResponse> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured") {
    return { ok: false, results: [], images: [], error: "unconfigured" };
  }

  let effectiveQuery = options.query.trim();
  if (!effectiveQuery) {
    return { ok: false, results: [], images: [], error: "empty_query" };
  }
  if (options.domains && options.domains.length > 0 && !/\bsite:/i.test(effectiveQuery)) {
    const cleanDomains = options.domains
      .map((d) => d.trim().toLowerCase().replace(/^www\./, ""))
      .filter(Boolean);
    if (cleanDomains.length === 1) {
      effectiveQuery = `${effectiveQuery} site:${cleanDomains[0]}`;
    } else if (cleanDomains.length > 1) {
      effectiveQuery = `${effectiveQuery} (${cleanDomains.map((d) => `site:${d}`).join(" OR ")})`;
    }
  }

  const payload: Record<string, unknown> = {
    query: effectiveQuery,
    limit: Math.max(1, Math.min(25, options.limit ?? 10)),
  };
  if (options.tbs) payload.tbs = options.tbs;
  if (options.categories && options.categories.length > 0) {
    payload.categories = options.categories;
  }
  if (options.scrapeOptions) {
    payload.scrapeOptions = options.scrapeOptions;
  }

  const res = await firecrawlFetchJson(transport, "/search", {
    method: "POST",
    body: payload,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
  });
  if (!res.ok || !res.data) {
    return { ok: false, results: [], images: [], httpStatus: res.status, error: res.error };
  }

  const rawData = res.data.data;
  const results: FirecrawlSearchResultItem[] = [];
  const images: Array<{ title: string; imageUrl: string; url: string }> = [];
  const seenUrls = new Set<string>();

  const pushWebOrNewsItem = (item: unknown, category?: string) => {
    if (!item || typeof item !== "object") return;
    const obj = item as Record<string, unknown>;
    const url = sanitizeHttpUrl(obj.url ?? obj.link);
    const title = sanitizeText(obj.title, 200);
    if (!url || !title) return;
    const key = url.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(key)) return;
    seenUrls.add(key);

    const meta = (obj.metadata || {}) as Record<string, unknown>;
    results.push({
      title,
      url,
      description: sanitizeText(obj.description ?? obj.snippet ?? meta.description, 320),
      publishedAt: normalizeIsoDate(
        obj.date ??
          obj.publishedDate ??
          obj.published_at ??
          meta.publishedTime ??
          meta["article:published_time"] ??
          meta.published_time
      ),
      imageUrl: sanitizeEditorialImageUrl(
        obj.imageUrl ??
          obj.image ??
          meta.ogImage ??
          meta["og:image"] ??
          meta.twitterImage ??
          meta["twitter:image"],
        url,
        false
      ),
      author: sanitizeText(obj.author ?? meta.author, 100),
      category,
      markdown: typeof obj.markdown === "string" ? obj.markdown.slice(0, 4000) : null,
    });
  };

  if (Array.isArray(rawData)) {
    for (const item of rawData) pushWebOrNewsItem(item, "web");
  } else if (rawData && typeof rawData === "object") {
    const grouped = rawData as Record<string, unknown>;
    if (Array.isArray(grouped.web)) {
      for (const item of grouped.web) pushWebOrNewsItem(item, "web");
    }
    if (Array.isArray(grouped.news)) {
      for (const item of grouped.news) pushWebOrNewsItem(item, "news");
    }
    if (Array.isArray(grouped.images)) {
      for (const img of grouped.images) {
        if (!img || typeof img !== "object") continue;
        const obj = img as Record<string, unknown>;
        const imageUrl = sanitizeHttpUrl(obj.imageUrl ?? obj.image);
        const pageUrl = sanitizeHttpUrl(obj.url ?? obj.link) || imageUrl;
        if (!imageUrl || !pageUrl) continue;
        images.push({
          title: sanitizeText(obj.title, 160) || "",
          imageUrl,
          url: pageUrl,
        });
      }
    }
  }

  return { ok: true, results, images, httpStatus: res.status };
}

/**
 * 2. Firecrawl Cloud `/v1/scrape` with JSON Mode structured extraction for an author profile page.
 */
export async function firecrawlScrapeAuthor(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: { authorName?: string | null; timeoutMs?: number } = {}
): Promise<FirecrawlScrapeAuthorResult | null> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = sanitizeHttpUrl(targetUrl);
  if (transport.mode === "unconfigured" || !cleanUrl) return null;

  const authorFocus = options.authorName?.trim()
    ? ` specifically for author "${options.authorName.trim()}"`
    : "";
  const prompt =
    `Extract the author profile metadata (display_name, concise bio, personal portrait avatar_url — NEVER a publication logo, ` +
    `author-scoped RSS/Atom feed_url if linked, verified external same_as profile URLs) and the list of published articles/essays ` +
    `written${authorFocus} on this page (with title, absolute url, published_at, summary, and cover_image_url).`;

  const res = await firecrawlFetchJson(transport, "/scrape", {
    method: "POST",
    body: {
      url: cleanUrl,
      formats: ["json"],
      onlyMainContent: false,
      jsonOptions: {
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt,
      },
    },
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
  });

  if (!res.ok || !res.data) {
    return {
      ok: false,
      url: cleanUrl,
      display_name: null,
      bio: null,
      avatar_url: null,
      feed_url: null,
      same_as: [],
      articles: [],
      httpStatus: res.status,
      error: res.error,
    };
  }

  const dataObj = (res.data.data ?? res.data) as Record<string, unknown>;
  const parsed = parseScrapeDataObject(dataObj, cleanUrl);
  parsed.httpStatus = res.status;
  return parsed;
}

/**
 * 3. Firecrawl Cloud `/v1/map` — discovers author profile and archive pagination URLs on a site.
 */
export async function firecrawlMap(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: FirecrawlMapOptions = {}
): Promise<FirecrawlMapResponse> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = sanitizeHttpUrl(targetUrl);
  if (transport.mode === "unconfigured" || !cleanUrl) {
    return {
      ok: false,
      links: [],
      error: transport.mode === "unconfigured" ? "unconfigured" : "invalid_url",
    };
  }

  const body: Record<string, unknown> = {
    url: cleanUrl,
    limit: Math.max(1, Math.min(100, options.limit ?? 25)),
  };
  if (options.search?.trim()) body.search = options.search.trim();
  if (options.includeSubdomains !== undefined) {
    body.includeSubdomains = options.includeSubdomains;
  }

  const res = await firecrawlFetchJson(transport, "/map", {
    method: "POST",
    body,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
  });
  if (!res.ok || !res.data) {
    return { ok: false, links: [], httpStatus: res.status, error: res.error };
  }

  const rawLinks = Array.isArray(res.data.links)
    ? res.data.links
    : Array.isArray((res.data.data as Record<string, unknown> | undefined)?.links)
      ? ((res.data.data as Record<string, unknown>).links as unknown[])
      : [];

  const links: string[] = [];
  const seen = new Set<string>();
  for (const raw of rawLinks) {
    const candidate =
      typeof raw === "string"
        ? raw
        : raw && typeof raw === "object"
          ? (raw as Record<string, unknown>).url
          : null;
    const clean = sanitizeHttpUrl(candidate, cleanUrl);
    if (!clean) continue;
    const key = clean.toLowerCase().replace(/\/+$/, "");
    if (seen.has(key)) continue;
    seen.add(key);
    links.push(clean);
  }

  return { ok: true, links, httpStatus: res.status };
}

/**
 * 4. Firecrawl Cloud `/v1/batch/scrape` — paginated author archive extraction in a single batch call.
 */
export async function firecrawlBatchScrape(
  env: FirecrawlEnv | undefined,
  urls: string[],
  options: FirecrawlBatchScrapeOptions = {}
): Promise<FirecrawlBatchScrapeResponse> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrls = Array.from(
    new Set(urls.map((u) => sanitizeHttpUrl(u)).filter((u): u is string => Boolean(u)))
  ).slice(0, MAX_BATCH_ARCHIVE_URLS);

  if (transport.mode === "unconfigured" || cleanUrls.length === 0) {
    return {
      ok: false,
      pages: [],
      articles: [],
      error: transport.mode === "unconfigured" ? "unconfigured" : "no_valid_urls",
    };
  }

  const authorFocus = options.authorName?.trim()
    ? ` written by "${options.authorName.trim()}"`
    : "";

  const res = await firecrawlFetchJson(transport, "/batch/scrape", {
    method: "POST",
    body: {
      urls: cleanUrls,
      formats: ["json"],
      onlyMainContent: false,
      jsonOptions: {
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt: `Extract author bio, portrait avatar_url, and all listed articles${authorFocus} from each archive page.`,
      },
    },
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
  });

  if (!res.ok || !res.data) {
    return { ok: false, pages: [], articles: [], httpStatus: res.status, error: res.error };
  }

  const jobId = typeof res.data.id === "string" ? res.data.id : undefined;
  let rawPages: unknown[] = Array.isArray(res.data.data) ? res.data.data : [];

  // Bounded polling if Firecrawl returned an async batch job ID with no inline data yet
  const maxPolls = Math.max(0, Math.min(3, options.maxPollAttempts ?? 2));
  const pollIntervalMs = Math.max(50, Math.min(1500, options.pollIntervalMs ?? 400));
  if (rawPages.length === 0 && jobId && maxPolls > 0) {
    for (let attempt = 0; attempt < maxPolls; attempt += 1) {
      await new Promise((resolve) => setTimeout(resolve, pollIntervalMs));
      const statusRes = await firecrawlFetchJson(
        transport,
        `/batch/scrape/${encodeURIComponent(jobId)}`,
        {
          method: "GET",
          timeoutMs: 4_000,
        }
      );
      if (!statusRes.ok || !statusRes.data) break;
      if (Array.isArray(statusRes.data.data) && statusRes.data.data.length > 0) {
        rawPages = statusRes.data.data;
        if (statusRes.data.status === "completed") break;
      }
      if (statusRes.data.status === "failed" || statusRes.data.status === "cancelled") break;
    }
  }

  const pages: FirecrawlScrapeAuthorResult[] = [];
  const mergedArticles: FirecrawlAuthorArticle[] = [];
  const seenArticleUrls = new Set<string>();

  for (let i = 0; i < rawPages.length; i += 1) {
    const raw = rawPages[i];
    if (!raw || typeof raw !== "object") continue;
    const parsed = parseScrapeDataObject(raw as Record<string, unknown>, cleanUrls[i] || cleanUrls[0]);
    pages.push(parsed);
    for (const art of parsed.articles) {
      const k = art.url.toLowerCase().replace(/\/+$/, "");
      if (seenArticleUrls.has(k)) continue;
      seenArticleUrls.add(k);
      mergedArticles.push(art);
    }
  }

  return {
    ok: true,
    jobId,
    pages,
    articles: mergedArticles.slice(0, MAX_ENRICHED_ARTICLES),
    httpStatus: res.status,
  };
}

/**
 * 5. Firecrawl Cloud `/v1/crawl` — multi-page author archive crawl when `/v1/map` indicates
 *    a deep multi-page archive (>5 pages under an author archive prefix).
 */
export async function firecrawlCrawl(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: FirecrawlCrawlOptions = {}
): Promise<FirecrawlCrawlResponse> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = sanitizeHttpUrl(targetUrl);
  if (transport.mode === "unconfigured" || !cleanUrl) {
    return {
      ok: false,
      pages: [],
      articles: [],
      error: transport.mode === "unconfigured" ? "unconfigured" : "invalid_url",
    };
  }

  const authorFocus = options.authorName?.trim()
    ? ` written by "${options.authorName.trim()}"`
    : "";

  const body: Record<string, unknown> = {
    url: cleanUrl,
    limit: Math.max(1, Math.min(15, options.limit ?? 8)),
    maxDepth: Math.max(1, Math.min(3, options.maxDepth ?? 2)),
    scrapeOptions: {
      formats: ["json"],
      onlyMainContent: false,
      jsonOptions: {
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt: `Extract author metadata and all articles${authorFocus} across this multi-page author archive.`,
      },
    },
  };
  if (options.includePaths && options.includePaths.length > 0) {
    body.includePaths = options.includePaths;
  }
  if (options.excludePaths && options.excludePaths.length > 0) {
    body.excludePaths = options.excludePaths;
  }

  const res = await firecrawlFetchJson(transport, "/crawl", {
    method: "POST",
    body,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
  });
  if (!res.ok || !res.data) {
    return { ok: false, pages: [], articles: [], httpStatus: res.status, error: res.error };
  }

  const jobId = typeof res.data.id === "string" ? res.data.id : undefined;
  let rawPages: unknown[] = Array.isArray(res.data.data) ? res.data.data : [];

  const maxPolls = Math.max(0, Math.min(3, options.maxPollAttempts ?? 2));
  const pollIntervalMs = Math.max(50, Math.min(1500, options.pollIntervalMs ?? 500));
  if (rawPages.length === 0 && jobId && maxPolls > 0) {
    for (let attempt = 0; attempt < maxPolls; attempt += 1) {
      await new Promise((resolve) => setTimeout(resolve, pollIntervalMs));
      const statusRes = await firecrawlFetchJson(transport, `/crawl/${encodeURIComponent(jobId)}`, {
        method: "GET",
        timeoutMs: 4_000,
      });
      if (!statusRes.ok || !statusRes.data) break;
      if (Array.isArray(statusRes.data.data) && statusRes.data.data.length > 0) {
        rawPages = statusRes.data.data;
        if (statusRes.data.status === "completed") break;
      }
      if (statusRes.data.status === "failed" || statusRes.data.status === "cancelled") break;
    }
  }

  const pages: FirecrawlScrapeAuthorResult[] = [];
  const mergedArticles: FirecrawlAuthorArticle[] = [];
  const seenArticleUrls = new Set<string>();

  for (const raw of rawPages) {
    if (!raw || typeof raw !== "object") continue;
    const parsed = parseScrapeDataObject(raw as Record<string, unknown>, cleanUrl);
    pages.push(parsed);
    for (const art of parsed.articles) {
      const k = art.url.toLowerCase().replace(/\/+$/, "");
      if (seenArticleUrls.has(k)) continue;
      seenArticleUrls.add(k);
      mergedArticles.push(art);
    }
  }

  return {
    ok: true,
    jobId,
    pages,
    articles: mergedArticles.slice(0, MAX_ENRICHED_ARTICLES),
    httpStatus: res.status,
  };
}

/**
 * 6. Firecrawl Cloud Monitor / Change-Tracking configuration payload for tracking
 *    author page bibliography & profile updates over time.
 */
export function firecrawlMonitorPayload(
  targetUrl: string,
  options: { authorId?: string; authorName?: string; tag?: string } = {}
): FirecrawlMonitorRequestPayload | null {
  const cleanUrl = sanitizeHttpUrl(targetUrl);
  if (!cleanUrl) return null;
  const safeTag =
    (options.tag || (options.authorId ? `author:${options.authorId}` : "author:monitor"))
      .replace(/[^a-zA-Z0-9:._-]/g, "_")
      .slice(0, 80);

  return {
    url: cleanUrl,
    formats: ["markdown", "changeTracking"],
    changeTrackingOptions: {
      modes: ["git-diff", "json"],
      schema: AUTHOR_PROFILE_JSON_SCHEMA,
      tag: safeTag,
      prompt: options.authorName
        ? `Track newly published articles, bio edits, or portrait updates for author "${options.authorName}".`
        : "Track newly published articles, bio edits, or portrait updates on this author page.",
    },
  };
}

function namesRoughlyMatch(targetName: string, candidateName: string): boolean {
  const a = targetName.trim().toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  const b = candidateName.trim().toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  if (!a || !b) return false;
  if (a === b || a.includes(b) || b.includes(a)) return true;
  const tokensA = a.split(/\s+/).filter((t) => t.length >= 2);
  const tokensB = new Set(b.split(/\s+/).filter((t) => t.length >= 2));
  if (tokensA.length === 0) return false;
  return tokensA.every((tok) => tokensB.has(tok));
}

const PROFILE_FEED_SUFFIX_RE =
  /(?:\/(?:feed|rss|rss\.xml|atom\.xml|feed\.xml|index\.xml)\/?|\.(?:rss|xml))$/i;

function normalizeProfileCandidateUrl(rawUrl: string): { profileUrl: string; discoveredFeedUrl: string | null } {
  try {
    const parsed = new URL(rawUrl);
    parsed.hash = "";
    let discoveredFeedUrl: string | null = null;
    if (PROFILE_FEED_SUFFIX_RE.test(parsed.pathname)) {
      discoveredFeedUrl = parsed.toString();
      parsed.search = "";
      parsed.pathname = parsed.pathname.replace(PROFILE_FEED_SUFFIX_RE, "/");
    } else if (/\/page\/\d+\/?$/i.test(parsed.pathname)) {
      parsed.search = "";
      parsed.pathname = parsed.pathname.replace(/\/page\/\d+\/?$/i, "/");
    }
    return { profileUrl: parsed.toString(), discoveredFeedUrl };
  } catch {
    return { profileUrl: rawUrl, discoveredFeedUrl: null };
  }
}

function isProfilePageCandidate(url: string, authorName: string, title?: string | null): boolean {
  const normAuthorTokens = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9\u4e00-\u9fff\s]+/g, " ")
    .split(/\s+/)
    .filter((t) => t.length >= 3);

  const lowerUrl = url.toLowerCase();
  const lowerTitle = (title || "").toLowerCase();
  const matchesAuthorToken =
    normAuthorTokens.length === 0 ||
    normAuthorTokens.some((tok) => lowerUrl.includes(tok) || lowerTitle.includes(tok));

  if (PROFILE_URL_SEGMENT_RE.test(url)) {
    return matchesAuthorToken;
  }

  const slug = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/['\u2019]/g, "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  if (slug.length >= 5) {
    try {
      const parsed = new URL(url);
      const path = parsed.pathname.toLowerCase().replace(/\/+$/, "");
      if (path.endsWith(`/${slug}`) || path.includes(`/${slug}/`)) {
        return true;
      }
    } catch {
      // ignore
    }
  }
  return false;
}

function isArticleOwnedByAuthor(
  article: FirecrawlAuthorArticle,
  input: FirecrawlAuthorEnrichmentInput
): boolean {
  const artHost = extractDomainFromUrl(article.url);
  if (!artHost) return false;
  const cleanDomain = input.domain.toLowerCase().replace(/^www\./, "");

  // Reject bare homepage links and directory/profile/contributor index pages as articles
  try {
    const p = new URL(article.url);
    if (!p.pathname || p.pathname === "/") return false;
    if (NON_ARTICLE_DIRECTORY_PATH_RE.test(p.pathname)) return false;
  } catch {
    return false;
  }

  if (CONTRIBUTOR_DIRECTORY_TITLE_RE.test(article.title)) return false;
  if (input.authorName && isBookReviewAboutAuthor(article.title, input.authorName)) {
    return false;
  }

  // On a verified personal site, same-domain articles belong to this author
  if (input.isPersonalSite && (artHost === cleanDomain || artHost.endsWith(`.${cleanDomain}`))) {
    if (article.author_name && input.authorName && !namesRoughlyMatch(input.authorName, article.author_name)) {
      return false;
    }
    return true;
  }

  // On X / Twitter, strictly require handle match in URL path
  if (artHost === "x.com" || artHost === "twitter.com") {
    const cleanHandle = (input.handle || "").trim().toLowerCase().replace(/^@+/, "");
    if (!cleanHandle) return false;
    try {
      const p = new URL(article.url);
      const segs = p.pathname.toLowerCase().split("/").filter(Boolean);
      return segs[0] === cleanHandle && (segs[1] === "status" || segs[1] === "article");
    } catch {
      return false;
    }
  }

  // On multi-author sites, reject articles explicitly attributed to a different writer
  if (article.author_name && input.authorName) {
    return namesRoughlyMatch(input.authorName, article.author_name);
  }
  return true;
}

/**
 * High-level Layer 2 Firecrawl Cloud fallback orchestrator.
 * Invoked ONLY when Layer 1 failed or returned insufficient data (missing avatar OR < 3 articles).
 */
export async function enrichAuthorViaFirecrawl(
  input: FirecrawlAuthorEnrichmentInput,
  env?: FirecrawlEnv
): Promise<FirecrawlAuthorEnrichmentResult> {
  const empty: FirecrawlAuthorEnrichmentResult = {
    usedFirecrawl: false,
    endpointsUsed: [],
    displayName: null,
    bio: null,
    avatarUrl: null,
    avatarSource: null,
    feedUrl: null,
    profileUrl: input.profileUrl || null,
    sameAs: [],
    articles: [],
    monitorPayload: null,
    errors: [],
  };

  if (!isFirecrawlConfigured(env)) {
    return empty;
  }

  const maxArticles = input.maxArticles ?? MAX_ENRICHED_ARTICLES;
  const endpointsUsed = new Set<FirecrawlEndpointName>();
  const errors: string[] = [];
  const sameAs = new Set<string>();
  const articles: FirecrawlAuthorArticle[] = [];
  const seenUrlIndex = new Map<string, number>();

  let displayName: string | null = null;
  let bio: string | null = null;
  let avatarUrl: string | null = input.existingAvatarUrl || null;
  let avatarSource: "firecrawl_scrape" | "firecrawl_search" | null = null;
  let feedUrl: string | null = null;
  let profileUrl: string | null = input.profileUrl || null;

  const appendArticle = (art: FirecrawlAuthorArticle) => {
    if (!isArticleOwnedByAuthor(art, input)) return;
    const key = art.url.toLowerCase().replace(/\/+$/, "");
    const existingIdx = seenUrlIndex.get(key);
    if (existingIdx !== undefined) {
      const existing = articles[existingIdx];
      if (!existing.cover_image_url && art.cover_image_url) {
        existing.cover_image_url = art.cover_image_url;
      }
      if (!existing.published_at && art.published_at) {
        existing.published_at = art.published_at;
      }
      if (!existing.summary && art.summary) {
        existing.summary = art.summary;
      }
      return;
    }
    if (articles.length >= maxArticles) return;
    seenUrlIndex.set(key, articles.length);
    articles.push(art);
  };

  const mergeScrapePage = (page: FirecrawlScrapeAuthorResult | null) => {
    if (!page || !page.ok) {
      if (page?.error) errors.push(`scrape:${page.error}`);
      return;
    }
    if (!displayName && page.display_name) displayName = page.display_name;
    if (!bio && page.bio) bio = page.bio;
    if (!avatarUrl && page.avatar_url) {
      avatarUrl = page.avatar_url;
      avatarSource = "firecrawl_scrape";
    }
    if (!feedUrl && page.feed_url) feedUrl = page.feed_url;
    for (const u of page.same_as) sameAs.add(u);
    for (const art of page.articles) appendArticle(art);
  };

  const cleanDomain = input.domain.trim().toLowerCase().replace(/^www\./, "");
  const cleanAuthor = input.authorName.trim();
  const isX = cleanDomain === "x.com" || cleanDomain === "twitter.com";

  // Step 1: If we already have a profile URL (or verified personal site homepage), scrape it directly in JSON Mode
  const directTarget =
    profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  if (directTarget) {
    endpointsUsed.add("scrape");
    const scraped = await firecrawlScrapeAuthor(env, directTarget, {
      authorName: cleanAuthor,
      timeoutMs: PROFILE_SCRAPE_TIMEOUT_MS,
    });
    mergeScrapePage(scraped);
  }

  // Step 2: If we still need a profile page, avatar, or >= 3 articles, run scoped Firecrawl Cloud Search
  const existingCount = input.existingArticlesCount ?? 0;
  if (!avatarUrl || existingCount + articles.length < 3 || (!profileUrl && !input.isPersonalSite)) {
    endpointsUsed.add("search");
    const searchQuery = isX && input.handle
      ? `site:x.com/${input.handle.replace(/^@+/, "")}`
      : cleanAuthor
        ? `"${cleanAuthor}"`
        : cleanDomain;
    const searchDomains = isX ? ["x.com", "twitter.com"] : [cleanDomain];
    const searchRes = await firecrawlSearch(env, {
      query: searchQuery,
      domains: searchDomains,
      limit: 12,
    });
    if (!searchRes.ok && searchRes.error) {
      errors.push(`search:${searchRes.error}`);
    }

    let discoveredProfileUrl: string | null = null;
    const searchCandidates: FirecrawlAuthorArticle[] = [];
    for (const r of searchRes.results) {
      if (
        !profileUrl &&
        !discoveredProfileUrl &&
        !isX &&
        isProfilePageCandidate(r.url, cleanAuthor, r.title)
      ) {
        const normalized = normalizeProfileCandidateUrl(r.url);
        discoveredProfileUrl = normalized.profileUrl;
        if (!feedUrl && normalized.discoveredFeedUrl) {
          feedUrl = normalized.discoveredFeedUrl;
        }
        continue;
      }
      searchCandidates.push({
        title: r.title,
        url: r.url,
        published_at: r.publishedAt,
        summary: r.description,
        source_name: extractDomainFromUrl(r.url) || cleanDomain,
        cover_image_url: r.imageUrl,
        author_name: r.author,
      });
    }

    // ALWAYS scrape the discovered author profile page FIRST so verified author-written works
    // take top priority over generic keyword search hits (which can include reviews/mentions).
    if (discoveredProfileUrl) {
      profileUrl = discoveredProfileUrl;
      sameAs.add(discoveredProfileUrl);
      endpointsUsed.add("scrape");
      const profileScraped = await firecrawlScrapeAuthor(env, discoveredProfileUrl, {
        authorName: cleanAuthor,
        timeoutMs: PROFILE_SCRAPE_TIMEOUT_MS,
      });
      mergeScrapePage(profileScraped);
    }

    // Only supplement from generic search results if the profile scrape did not already supply >= 3 articles
    if (existingCount + articles.length < 3) {
      for (const candidate of searchCandidates) {
        appendArticle(candidate);
      }
    }
  }

  // Step 3: If we have an author profile / personal site URL and still have < 3 articles,
  // use `/v1/map` to discover archive pagination URLs -> `/v1/batch/scrape` (2-5 pages) or `/v1/crawl` (>5 pages)
  const mapRoot = profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  if (mapRoot && existingCount + articles.length < 3) {
    endpointsUsed.add("map");
    const mapRes = await firecrawlMap(env, mapRoot, {
      search: cleanAuthor || "articles",
      limit: 20,
    });
    if (!mapRes.ok && mapRes.error) {
      errors.push(`map:${mapRes.error}`);
    } else if (mapRes.links.length > 0) {
      const archiveUrls = mapRes.links.filter((link) => {
        if (link.toLowerCase().replace(/\/+$/, "") === mapRoot.toLowerCase().replace(/\/+$/, "")) {
          return false;
        }
        return ARCHIVE_PAGINATION_RE.test(link) || isProfilePageCandidate(link, cleanAuthor);
      });

      if (archiveUrls.length > MAX_BATCH_ARCHIVE_URLS) {
        // Multi-page deep archive -> use `/v1/crawl`
        endpointsUsed.add("crawl");
        const crawlRes = await firecrawlCrawl(env, mapRoot, {
          authorName: cleanAuthor,
          limit: 8,
          maxDepth: 2,
        });
        if (!crawlRes.ok && crawlRes.error) {
          errors.push(`crawl:${crawlRes.error}`);
        }
        for (const page of crawlRes.pages) mergeScrapePage(page);
      } else if (archiveUrls.length > 0) {
        // Bounded paginated archive -> use `/v1/batch/scrape`
        endpointsUsed.add("batch_scrape");
        const batchRes = await firecrawlBatchScrape(env, archiveUrls.slice(0, MAX_BATCH_ARCHIVE_URLS), {
          authorName: cleanAuthor,
        });
        if (!batchRes.ok && batchRes.error) {
          errors.push(`batch_scrape:${batchRes.error}`);
        }
        for (const page of batchRes.pages) mergeScrapePage(page);
      }
    }
  }

  const monitorTarget = profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  const monitorPayload = monitorTarget
    ? firecrawlMonitorPayload(monitorTarget, { authorName: cleanAuthor })
    : null;

  return {
    usedFirecrawl: endpointsUsed.size > 0,
    endpointsUsed: Array.from(endpointsUsed),
    displayName,
    bio,
    avatarUrl: avatarUrl === input.existingAvatarUrl ? null : avatarUrl,
    avatarSource,
    feedUrl,
    profileUrl,
    sameAs: Array.from(sameAs).slice(0, 20),
    articles: articles.slice(0, maxArticles),
    monitorPayload,
    errors,
  };
}
