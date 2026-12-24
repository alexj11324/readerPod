/**
 * ReaderPod Canonical Edge Feed Fetcher (`POST /v1/feeds/fetch`) & Request-ID Correlation
 * (Issues #49 & #30, built directly on Content G #38 `feed-parser.ts` / `feedsmith_v1` SSOT)
 *
 * Guarantees:
 * - Zero duplicate XML/RSS/Atom/JSON parsers: delegates 100% of feed parsing to `parseCanonicalFeed`.
 * - Free-only: zero Firecrawl, zero LLM, zero paid third-party calls.
 * - SSRF-hardened: validates both initial URL and any discovered alternate feed URL via `isSafePublicHttpUrl`.
 * - Honest error classification: separates 401/403/404/429/5xx/timeout/parse_failed/no_feed_found/unsafe_url;
 *   never misclassifies upstream HTTP failures as offline.
 * - Conditional caching: forwards `If-None-Match` / `If-Modified-Since` and returns structured `not_modified` on HTTP 304.
 * - Privacy-safe `X-Request-Id`: validates client request IDs strictly against `^[A-Za-z0-9_-]{8,64}$`.
 */

import { IsolateSingleFlightCoordinator } from "./single-flight";
import {
  FEED_PARSER_VERSION,
  isSafePublicHttpUrl,
  parseCanonicalFeed,
  resolveFeedUrl,
  type CanonicalFeedDocument,
  type CanonicalFeedEnclosure,
  type CanonicalFeedEntry,
  type CanonicalFeedFormat,
  type CanonicalPodcastMeta,
  type FeedBodyCompleteness,
  type FeedSummaryLinkSpan,
} from "./feed-parser";
import { capturePostHogEvent, type PostHogEnv } from "./authors";
import {
  isRssHubContainerUnsupportedSocialRoute,
  loadRssHubRadarRules,
  matchRssHubRadarRoute,
  resolveRssHubTransport,
  type RssHubEnv,
} from "./author-rsshub";
import { fetchFromRssHubContainerDetailed } from "./rsshub-container";
import {
  READERPOD_FEED_UA,
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
  sha256Hex,
  type ParsedRssHubRoute,
} from "./rsshub-route";

export const FEED_FETCH_CONTRACT_VERSION = 1 as const;
export const RSSHUB_FEED_CACHE_PREFIX = "feeds/rsshub-cache/v1/";
export const RSSHUB_FEED_CACHE_TTL_MS = 15 * 60 * 1000;
export const RSSHUB_FEED_STALE_TTL_MS = 24 * 60 * 60 * 1000;
export const RSSHUB_STALE_REVALIDATE_SOFT_TIMEOUT_MS = 4_000;
export const FEED_CACHE_STATUS_HEADER = "X-ReaderPod-Feed-Cache";
const FEED_FETCH_TIMEOUT_MS = 12_000;
export const RSSHUB_FETCH_TIMEOUT_MS = 28_000;
const FEED_DISCOVERY_CANDIDATE_TIMEOUT_MS = 8_000;
const MAX_DISCOVERY_CANDIDATES = 4;
const MAX_FEED_BODY_BYTES = 4 * 1024 * 1024;
const SAFE_REQUEST_ID_RE = /^[A-Za-z0-9_-]{8,64}$/;
const TRACKING_QUERY_PARAMS = new Set([
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
  "utm_id",
  "fbclid",
  "gclid",
  "mc_cid",
  "mc_eid",
  "spm",
  "from",
  "isappinstalled",
]);

export type FeedFetchErrorCategory =
  | "invalid_url"
  | "unsafe_url"
  | "http_401"
  | "http_403"
  | "http_404"
  | "http_429"
  | "http_5xx"
  | "http_other"
  | "timeout"
  | "network"
  | "parse_failed"
  | "no_feed_found"
  | "payload_too_large"
  | "rsshub_unavailable";

export interface CanonicalFeedMediaItem {
  url: string;
  mime_type: string | null;
  kind: "image" | "audio" | "video" | "other";
}

export interface EdgeFeedEntryDTO {
  guid: string | null;
  url: string;
  canonical_url: string;
  title: string;
  published_at: string | null;
  updated_at: string | null;
  authors: string[];
  primary_author: string | null;
  summary_text: string | null;
  /** UTF-16 spans in the exact plain summary; not a body or a readability grant. */
  summary_rich_spans?: FeedSummaryLinkSpan[];
  content_html: string | null;
  content_text: string | null;
  has_full_content: boolean;
  body_completeness: FeedBodyCompleteness;
  content_version: number;
  source_name: string | null;
  cover_image_url: string | null;
  media: CanonicalFeedMediaItem[];
  enclosures: CanonicalFeedEnclosure[];
  podcast: CanonicalPodcastMeta | null;
  categories: string[];
}

export interface EdgeFeedFetchResponse {
  contract_version: typeof FEED_FETCH_CONTRACT_VERSION;
  status: "ok" | "not_modified";
  not_modified: boolean;
  parser_version: typeof FEED_PARSER_VERSION;
  content_version: number;
  format: CanonicalFeedFormat | null;
  feed_url: string;
  resolved_feed_url: string;
  site_url: string | null;
  title: string | null;
  description: string | null;
  avatar_url: string | null;
  author_name: string | null;
  distinct_authors: string[];
  etag: string | null;
  last_modified: string | null;
  upstream_status: number;
  fetched_at: string;
  request_id: string;
  discovered_via?: "rsshub_radar";
  entries: EdgeFeedEntryDTO[];
}

export interface EdgeFeedFetchErrorResponse {
  contract_version: typeof FEED_FETCH_CONTRACT_VERSION;
  status: "error";
  code: FeedFetchErrorCategory;
  error_category: FeedFetchErrorCategory;
  upstream_status: number | null;
  retry_after_seconds: number | null;
  message: string;
  request_id: string;
}

export interface FeedFetchEnv extends RssHubEnv, PostHogEnv {}

export type FeedCacheStatus = "HIT" | "STALE" | "MISS";

export interface HandleFeedFetchOptions {
  staleRevalidateSoftTimeoutMs?: number;
}

/**
 * Accepts a safe client-provided `X-Request-Id` (`^[A-Za-z0-9_-]{8,64}$`) or generates a fresh UUIDv4.
 * Rejects URLs, emails, whitespace, tokens, or oversized strings to guarantee zero PII leakage.
 */
export function resolveSafeRequestId(request: Request): string {
  const incoming = (request.headers.get("X-Request-Id") || "").trim();
  if (incoming && SAFE_REQUEST_ID_RE.test(incoming) && !incoming.startsWith("eyJ")) {
    return incoming;
  }
  return crypto.randomUUID();
}

/**
 * Returns a Response carrying the safe `X-Request-Id` header without mutating immutable responses.
 * Preserves 101 WebSocket upgrades and avoids redundant stream wrapping when `X-Request-Id` is already present.
 */
export function withRequestIdHeader(response: Response, requestId: string): Response {
  if (response.status < 200 || response.status > 599 || response.headers.get("X-Request-Id")) {
    return response;
  }
  const headers = new Headers(response.headers);
  headers.set("X-Request-Id", requestId);
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

export function classifyUpstreamHttpStatus(status: number): FeedFetchErrorCategory {
  if (status === 401) return "http_401";
  if (status === 403) return "http_403";
  if (status === 404 || status === 410) return "http_404";
  if (status === 429) return "http_429";
  if (status >= 500 && status <= 599) return "http_5xx";
  return "http_other";
}

function parseRetryAfterSeconds(raw: string | null): number | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const asInt = Number.parseInt(trimmed, 10);
  if (Number.isFinite(asInt) && String(asInt) === trimmed && asInt >= 0) {
    return Math.min(asInt, 3600);
  }
  const parsedDate = Date.parse(trimmed);
  if (Number.isFinite(parsedDate)) {
    const deltaSec = Math.ceil((parsedDate - Date.now()) / 1000);
    return Math.max(0, Math.min(deltaSec, 3600));
  }
  return null;
}

export function canonicalizeEntryUrl(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    parsed.hash = "";
    for (const key of Array.from(parsed.searchParams.keys())) {
      if (TRACKING_QUERY_PARAMS.has(key.toLowerCase())) {
        parsed.searchParams.delete(key);
      }
    }
    return parsed.toString();
  } catch {
    return rawUrl;
  }
}

function classifyMediaKind(url: string, mime: string | null): "image" | "audio" | "video" | "other" {
  const m = (mime || "").toLowerCase();
  if (m.startsWith("image/") || /\.(?:jpe?g|png|webp|gif|avif)(?:[?#]|$)/i.test(url)) return "image";
  if (m.startsWith("audio/") || /\.(?:mp3|m4a|aac|ogg|opus|wav)(?:[?#]|$)/i.test(url)) return "audio";
  if (m.startsWith("video/") || /\.(?:mp4|m3u8|webm|mov)(?:[?#]|$)/i.test(url)) return "video";
  return "other";
}

function buildEntryMedia(entry: CanonicalFeedEntry): CanonicalFeedMediaItem[] {
  const media: CanonicalFeedMediaItem[] = [];
  const seen = new Set<string>();
  const push = (url: string | null | undefined, mime: string | null) => {
    if (!url) return;
    const key = url.trim().toLowerCase();
    if (!key || seen.has(key)) return;
    seen.add(key);
    media.push({
      url: url.trim(),
      mime_type: mime,
      kind: classifyMediaKind(url.trim(), mime),
    });
  };
  if (entry.cover_image_url) {
    push(entry.cover_image_url, null);
  }
  for (const enc of entry.enclosures) {
    push(enc.url, enc.type);
  }
  return media;
}

function mapCanonicalEntry(entry: CanonicalFeedEntry): EdgeFeedEntryDTO {
  return {
    guid: entry.guid,
    url: entry.url,
    canonical_url: canonicalizeEntryUrl(entry.url),
    title: entry.title,
    published_at: entry.published_at,
    updated_at: entry.updated_at,
    authors: entry.authors,
    primary_author: entry.primary_author,
    summary_text: entry.summary_text,
    ...(entry.summary_rich_spans?.length ? { summary_rich_spans: entry.summary_rich_spans } : {}),
    content_html: entry.content_html,
    content_text: entry.content_text,
    has_full_content: entry.has_full_content,
    body_completeness: entry.body_completeness,
    content_version: 1,
    source_name: entry.source_name,
    cover_image_url: entry.cover_image_url,
    media: buildEntryMedia(entry),
    enclosures: entry.enclosures,
    podcast: entry.podcast,
    categories: entry.categories,
  };
}

function extractHtmlAttribute(tag: string, name: string): string | null {
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re = new RegExp(`\\b${escaped}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'=<>` + "`" + `]+))`, "i");
  const match = re.exec(tag);
  const val = match?.[1] ?? match?.[2] ?? match?.[3];
  return val ? val.trim() : null;
}

export function discoverAlternateFeedUrlsFromHtml(html: string, baseUrl: string): string[] {
  const headScope = html.slice(0, 131_072);
  const primary: string[] = [];
  const secondary: string[] = [];

  for (const match of headScope.matchAll(/<link\b[^>]*>/gi)) {
    const tag = match[0];
    const rel = (extractHtmlAttribute(tag, "rel") || "").toLowerCase().split(/\s+/);
    if (!rel.includes("alternate")) continue;
    const type = (extractHtmlAttribute(tag, "type") || "").toLowerCase();
    if (
      !type.includes("application/rss+xml") &&
      !type.includes("application/atom+xml") &&
      !type.includes("application/feed+json") &&
      !type.includes("application/json")
    ) {
      continue;
    }
    const resolved = resolveFeedUrl(extractHtmlAttribute(tag, "href"), baseUrl);
    if (!resolved) continue;
    const title = (extractHtmlAttribute(tag, "title") || "").toLowerCase();
    if (resolved.toLowerCase().includes("/comments/") || title.includes("comments")) {
      secondary.push(resolved);
    } else {
      primary.push(resolved);
    }
  }

  for (const match of headScope.matchAll(/<a\b[^>]*>/gi)) {
    const tag = match[0];
    const resolved = resolveFeedUrl(extractHtmlAttribute(tag, "href"), baseUrl);
    if (!resolved) continue;
    try {
      const path = new URL(resolved).pathname.toLowerCase();
      const isFeedLink =
        path === "/feed" ||
        path === "/feed/" ||
        path === "/rss" ||
        path === "/rss/" ||
        path.endsWith("/rss.xml") ||
        path.endsWith("/atom.xml") ||
        path.endsWith("/feed.xml") ||
        path.endsWith("/index.xml") ||
        path.endsWith(".rss") ||
        path.endsWith(".atom");
      if (isFeedLink && !path.includes("/comments/")) {
        secondary.push(resolved);
      }
    } catch {
      // ignore invalid URL
    }
  }

  const unique: string[] = [];
  const seen = new Set<string>();
  for (const candidate of [...primary, ...secondary]) {
    const key = candidate.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      unique.push(candidate);
    }
  }
  return unique.slice(0, MAX_DISCOVERY_CANDIDATES);
}

interface UpstreamFetchResult {
  ok: boolean;
  status: number;
  finalUrl: string;
  contentType: string;
  etag: string | null;
  lastModified: string | null;
  retryAfterSeconds: number | null;
  body: string;
  errorCategory?: FeedFetchErrorCategory;
  errorMessage?: string;
}

async function fetchUpstreamFeedUrl(
  url: string,
  options: { etag?: string | null; lastModified?: string | null; timeoutMs: number }
): Promise<UpstreamFetchResult> {
  const headers: Record<string, string> = {
    "User-Agent": READERPOD_FEED_UA,
    Accept:
      "application/atom+xml, application/rss+xml, application/feed+json, application/xml, text/xml;q=0.9, text/html;q=0.8, */*;q=0.7",
  };
  if (options.etag) headers["If-None-Match"] = options.etag;
  if (options.lastModified) headers["If-Modified-Since"] = options.lastModified;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs);
  try {
    const resp = await fetch(url, {
      method: "GET",
      headers,
      redirect: "follow",
      signal: controller.signal,
    });
    const finalUrl = resp.url || url;
    if (!isSafePublicHttpUrl(finalUrl)) {
      return {
        ok: false,
        status: 0,
        finalUrl,
        contentType: "",
        etag: null,
        lastModified: null,
        retryAfterSeconds: null,
        body: "",
        errorCategory: "unsafe_url",
        errorMessage: "Feed redirected to a restricted or non-public address.",
      };
    }

    const etag = resp.headers.get("ETag") || null;
    const lastModified = resp.headers.get("Last-Modified") || null;
    const contentType = resp.headers.get("Content-Type") || "";
    const retryAfterSeconds = parseRetryAfterSeconds(resp.headers.get("Retry-After"));

    if (resp.status === 304) {
      return {
        ok: true,
        status: 304,
        finalUrl,
        contentType,
        etag,
        lastModified,
        retryAfterSeconds: null,
        body: "",
      };
    }

    if (resp.status < 200 || resp.status >= 300) {
      const cat = classifyUpstreamHttpStatus(resp.status);
      return {
        ok: false,
        status: resp.status,
        finalUrl,
        contentType,
        etag,
        lastModified,
        retryAfterSeconds,
        body: "",
        errorCategory: cat,
        errorMessage: `Feed origin returned HTTP ${resp.status}.`,
      };
    }

    const contentLengthHeader = resp.headers.get("Content-Length");
    if (contentLengthHeader) {
      const declaredBytes = Number.parseInt(contentLengthHeader, 10);
      if (Number.isFinite(declaredBytes) && declaredBytes > MAX_FEED_BODY_BYTES) {
        return {
          ok: false,
          status: resp.status,
          finalUrl,
          contentType,
          etag,
          lastModified,
          retryAfterSeconds: null,
          body: "",
          errorCategory: "payload_too_large",
          errorMessage: "Feed response exceeded maximum allowed size.",
        };
      }
    }

    const body = await resp.text();
    if (body.length > MAX_FEED_BODY_BYTES) {
      return {
        ok: false,
        status: resp.status,
        finalUrl,
        contentType,
        etag,
        lastModified,
        retryAfterSeconds: null,
        body: "",
        errorCategory: "payload_too_large",
        errorMessage: "Feed response exceeded maximum allowed size.",
      };
    }

    return {
      ok: true,
      status: resp.status,
      finalUrl,
      contentType,
      etag,
      lastModified,
      retryAfterSeconds: null,
      body,
    };
  } catch (err) {
    const isAbort =
      err instanceof Error &&
      (err.name === "AbortError" || err.message.toLowerCase().includes("abort") || err.message.toLowerCase().includes("timeout"));
    return {
      ok: false,
      status: 0,
      finalUrl: url,
      contentType: "",
      etag: null,
      lastModified: null,
      retryAfterSeconds: null,
      body: "",
      errorCategory: isAbort ? "timeout" : "network",
      errorMessage: isAbort ? "Feed request timed out." : "Feed upstream connection failed.",
    };
  } finally {
    clearTimeout(timer);
  }
}

function recordFeedFetchFailure(
  env: FeedFetchEnv | undefined,
  ctx: ExecutionContext | undefined,
  details: {
    errorCode: FeedFetchErrorCategory;
    isRssHub: boolean;
    startedAt: number;
    upstreamStatus: number | null;
    httpStatus: number;
    requestId: string;
    discoveredVia?: "rsshub_radar";
  }
): void {
  capturePostHogEvent(
    env,
    "edge_feed_fetch_failed",
    {
      error_code: details.errorCode,
      is_rsshub: details.isRssHub,
      duration_ms: Math.max(0, Date.now() - details.startedAt),
      upstream_status: details.upstreamStatus,
      http_status: details.httpStatus,
      request_id: details.requestId,
      ...(details.discoveredVia ? { discovered_via: details.discoveredVia } : {}),
    },
    ctx
  );
}

function errorJson(
  status: number,
  category: FeedFetchErrorCategory,
  message: string,
  requestId: string,
  extra: { upstreamStatus?: number | null; retryAfterSeconds?: number | null } = {}
): Response {
  const payload: EdgeFeedFetchErrorResponse = {
    contract_version: FEED_FETCH_CONTRACT_VERSION,
    status: "error",
    code: category,
    error_category: category,
    upstream_status: extra.upstreamStatus ?? null,
    retry_after_seconds: extra.retryAfterSeconds ?? null,
    message,
    request_id: requestId,
  };
  const headers: Record<string, string> = {
    "Cache-Control": "no-store",
    "X-Request-Id": requestId,
  };
  if (extra.retryAfterSeconds != null && extra.retryAfterSeconds > 0) {
    headers["Retry-After"] = String(extra.retryAfterSeconds);
  }
  return Response.json(payload, { status, headers });
}

function buildSuccessResponse(
  doc: CanonicalFeedDocument,
  requestedUrl: string,
  resolvedUrl: string,
  upstream: UpstreamFetchResult,
  requestId: string,
  options: {
    siteUrlOverride?: string | null;
    discoveredVia?: "rsshub_radar";
    cacheStatus?: FeedCacheStatus;
  } = {}
): Response {
  const payload: EdgeFeedFetchResponse = {
    contract_version: FEED_FETCH_CONTRACT_VERSION,
    status: "ok",
    not_modified: false,
    parser_version: doc.parser_version,
    content_version: 1,
    format: doc.format,
    feed_url: requestedUrl,
    resolved_feed_url: resolvedUrl,
    site_url: options.siteUrlOverride !== undefined ? options.siteUrlOverride : doc.site_url,
    title: doc.title,
    description: doc.description,
    avatar_url: doc.avatar_url,
    author_name: doc.author_name,
    distinct_authors: doc.distinct_authors,
    etag: upstream.etag,
    last_modified: upstream.lastModified,
    upstream_status: upstream.status,
    fetched_at: new Date().toISOString(),
    request_id: requestId,
    ...(options.discoveredVia ? { discovered_via: options.discoveredVia } : {}),
    entries: doc.entries.map(mapCanonicalEntry),
  };
  const headers: Record<string, string> = {
    "Cache-Control": options.cacheStatus === "STALE" ? "no-store" : "private, max-age=60",
    "X-Request-Id": requestId,
  };
  if (options.cacheStatus) {
    headers[FEED_CACHE_STATUS_HEADER] = options.cacheStatus;
  }
  return Response.json(payload, {
    status: 200,
    headers,
  });
}

export interface CachedRssHubFeedPayload {
  cached_at: number;
  resolved_feed_url: string;
  site_url: string | null;
  upstream_status: number;
  etag: string | null;
  last_modified: string | null;
  document: CanonicalFeedDocument;
}

export interface RssHubFeedCacheReadResult {
  entry: CachedRssHubFeedPayload;
  freshness: "fresh" | "stale";
}

type RssHubLiveFetchResult =
  | {
      ok: true;
      cachedPayload: CachedRssHubFeedPayload;
      contentType: string;
    }
  | {
      ok: false;
      status: number;
      category: FeedFetchErrorCategory;
      message: string;
      upstreamStatus: number | null;
      retryAfterSeconds: number | null;
    };

const SOFT_TIMEOUT_SENTINEL = Symbol("rsshub_soft_timeout");
const rssHubRefreshFlight = new IsolateSingleFlightCoordinator<RssHubLiveFetchResult>(60_000);

export async function buildRssHubFeedCacheKey(canonicalRssHubUrl: string): Promise<string> {
  const hash = await sha256Hex(canonicalRssHubUrl.toLowerCase());
  return `${RSSHUB_FEED_CACHE_PREFIX}${hash}.json`;
}

export async function readRssHubFeedCache(
  env: FeedFetchEnv | undefined,
  canonicalRssHubUrl: string
): Promise<RssHubFeedCacheReadResult | null> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return null;
  try {
    const key = await buildRssHubFeedCacheKey(canonicalRssHubUrl);
    const obj = await bucket.get(key);
    if (!obj) return null;
    const parsed = (await obj.json()) as Partial<CachedRssHubFeedPayload>;
    if (
      typeof parsed?.cached_at === "number" &&
      Number.isFinite(parsed.cached_at) &&
      parsed.document &&
      Array.isArray(parsed.document.entries)
    ) {
      const ageMs = Date.now() - parsed.cached_at;
      if (ageMs >= -60_000 && ageMs <= RSSHUB_FEED_CACHE_TTL_MS) {
        return { entry: parsed as CachedRssHubFeedPayload, freshness: "fresh" };
      }
      if (ageMs > RSSHUB_FEED_CACHE_TTL_MS && ageMs <= RSSHUB_FEED_STALE_TTL_MS) {
        return { entry: parsed as CachedRssHubFeedPayload, freshness: "stale" };
      }
    }
  } catch {
    // Ignore corrupted cache entries and fall through to live fetch
  }
  return null;
}

export async function writeRssHubFeedCache(
  env: FeedFetchEnv | undefined,
  canonicalRssHubUrl: string,
  payload: CachedRssHubFeedPayload
): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  try {
    const key = await buildRssHubFeedCacheKey(canonicalRssHubUrl);
    await bucket.put(key, JSON.stringify(payload), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    });
  } catch {
    // Best-effort cache write
  }
}

function extractRawFeedSiteUrl(rawBody: string): string | null {
  const trimmed = rawBody.trimStart();
  if (!trimmed) return null;
  if (trimmed.startsWith("{")) {
    try {
      const parsed = JSON.parse(trimmed) as { home_page_url?: unknown };
      if (typeof parsed.home_page_url === "string" && isSafePublicHttpUrl(parsed.home_page_url.trim())) {
        return parsed.home_page_url.trim();
      }
    } catch {
      return null;
    }
    return null;
  }

  // Inspect only channel/feed header before the first <item> or <entry> so we get the feed's own <link>.
  const firstItemIdx = trimmed.search(/<(?:item|entry)\b/i);
  const head = firstItemIdx >= 0 ? trimmed.slice(0, firstItemIdx) : trimmed.slice(0, 8_192);

  // RSS 2.0 <link>https://...</link>
  const rssLinkMatch = /<link\b[^>]*>\s*(?:<!\[CDATA\[)?\s*(https?:\/\/[^<\s\]]+)\s*(?:\]\]>)?\s*<\/link>/i.exec(head);
  if (rssLinkMatch?.[1] && isSafePublicHttpUrl(rssLinkMatch[1].trim())) {
    return rssLinkMatch[1].trim();
  }

  // Atom <link rel="alternate" href="https://..."/>
  for (const tagMatch of head.matchAll(/<link\b[^>]*>/gi)) {
    const tag = tagMatch[0];
    const rel = (extractHtmlAttribute(tag, "rel") || "alternate").toLowerCase();
    if (rel !== "alternate") continue;
    const href = extractHtmlAttribute(tag, "href");
    if (href && isSafePublicHttpUrl(href)) {
      return href;
    }
  }
  return null;
}

export async function fetchRawRssHubRoute(
  route: ParsedRssHubRoute,
  env: FeedFetchEnv | undefined,
  options: { timeoutMs?: number; keepWarm?: boolean } = {}
): Promise<
  | { ok: true; status: number; body: string; contentType: string; etag: string | null; lastModified: string | null }
  | { ok: false; status: number; category: FeedFetchErrorCategory; message: string; upstreamStatus: number | null; retryAfterSeconds: number | null }
> {
  const transport = resolveRssHubTransport(env);
  if (transport.kind === "none") {
    return {
      ok: false,
      status: 503,
      category: "rsshub_unavailable",
      message: "RSSHub feed transport is not configured in this environment.",
      upstreamStatus: null,
      retryAfterSeconds: null,
    };
  }

  const timeoutMs = options.timeoutMs ?? RSSHUB_FETCH_TIMEOUT_MS;
  const accept =
    "application/atom+xml, application/rss+xml, application/feed+json, application/xml, text/xml;q=0.9, */*;q=0.7";

  let resp: Response | null = null;
  if (transport.kind === "container") {
    if (isRssHubContainerUnsupportedSocialRoute(route.routePath)) {
      return {
        ok: false,
        status: 503,
        category: "rsshub_unavailable",
        message: "This social RSSHub route requires upstream session authentication not configured on serverless RssHubContainer.",
        upstreamStatus: null,
        retryAfterSeconds: null,
      };
    }
    const containerResult = await fetchFromRssHubContainerDetailed(env, route.routePath, {
      timeoutMs,
      keepWarm: options.keepWarm,
      userAgent: READERPOD_FEED_UA,
      accept,
    });
    if (!containerResult.ok) {
      if (containerResult.reason === "timeout") {
        return {
          ok: false,
          status: 504,
          category: "timeout",
          message: "RSSHub route request timed out.",
          upstreamStatus: null,
          retryAfterSeconds: null,
        };
      }
      return {
        ok: false,
        status: 503,
        category: "rsshub_unavailable",
        message: "RSSHub container is currently unavailable.",
        upstreamStatus: null,
        retryAfterSeconds: null,
      };
    }
    resp = containerResult.response;
  } else {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      resp = await fetch(`${transport.baseUrl}${route.routePath}`, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: {
          "User-Agent": READERPOD_FEED_UA,
          Accept: accept,
        },
      });
    } catch (err) {
      const isAbort =
        err instanceof Error &&
        (err.name === "AbortError" ||
          err.message.toLowerCase().includes("abort") ||
          err.message.toLowerCase().includes("timeout"));
      return {
        ok: false,
        status: isAbort ? 504 : 503,
        category: isAbort ? "timeout" : "rsshub_unavailable",
        message: isAbort ? "RSSHub route request timed out." : "RSSHub upstream connection failed.",
        upstreamStatus: null,
        retryAfterSeconds: null,
      };
    } finally {
      clearTimeout(timer);
    }
  }

  const etag = resp.headers.get("ETag") || null;
  const lastModified = resp.headers.get("Last-Modified") || null;
  const contentType = resp.headers.get("Content-Type") || "";
  const retryAfterSeconds = parseRetryAfterSeconds(resp.headers.get("Retry-After"));

  if (resp.status < 200 || resp.status >= 300) {
    await resp.body?.cancel().catch(() => {});
    const cat = classifyUpstreamHttpStatus(resp.status);
    const httpStatus = cat === "http_429" ? 429 : 502;
    return {
      ok: false,
      status: httpStatus,
      category: cat,
      message: `RSSHub route returned HTTP ${resp.status}.`,
      upstreamStatus: resp.status,
      retryAfterSeconds,
    };
  }

  const contentLengthHeader = resp.headers.get("Content-Length");
  if (contentLengthHeader) {
    const declaredBytes = Number.parseInt(contentLengthHeader, 10);
    if (Number.isFinite(declaredBytes) && declaredBytes > MAX_FEED_BODY_BYTES) {
      await resp.body?.cancel().catch(() => {});
      return {
        ok: false,
        status: 502,
        category: "payload_too_large",
        message: "RSSHub feed response exceeded maximum allowed size.",
        upstreamStatus: resp.status,
        retryAfterSeconds: null,
      };
    }
  }

  const body = await resp.text();
  if (body.length > MAX_FEED_BODY_BYTES) {
    return {
      ok: false,
      status: 502,
      category: "payload_too_large",
      message: "RSSHub feed response exceeded maximum allowed size.",
      upstreamStatus: resp.status,
      retryAfterSeconds: null,
    };
  }

  return {
    ok: true,
    status: resp.status,
    body,
    contentType,
    etag,
    lastModified,
  };
}

function buildRssHubCachedSuccessResponse(
  entry: CachedRssHubFeedPayload,
  requestedUrl: string,
  resolvedUrl: string,
  maxEntries: number,
  requestId: string,
  options: {
    discoveredVia?: "rsshub_radar";
    cacheStatus: FeedCacheStatus;
    contentType?: string;
  }
): Response {
  const slicedDoc: CanonicalFeedDocument = {
    ...entry.document,
    entries: entry.document.entries.slice(0, maxEntries),
  };
  const upstreamMeta: UpstreamFetchResult = {
    ok: true,
    status: entry.upstream_status,
    finalUrl: resolvedUrl,
    contentType: options.contentType ?? "application/xml",
    etag: entry.etag,
    lastModified: entry.last_modified,
    retryAfterSeconds: null,
    body: "",
  };
  return buildSuccessResponse(slicedDoc, requestedUrl, resolvedUrl, upstreamMeta, requestId, {
    siteUrlOverride: entry.site_url,
    discoveredVia: options.discoveredVia,
    cacheStatus: options.cacheStatus,
  });
}

// Strip characters disallowed by XML 1.0 (https://www.w3.org/TR/xml/#charsets)
// so strict XML parsers (Python feedparser/expat) never fail with bozo=1.
const XML_1_0_INVALID_CHARS_RE = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/g;

function escapeXmlText(raw: string): string {
  return raw
    .replace(XML_1_0_INVALID_CHARS_RE, "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

/**
 * Serializes a cached `CanonicalFeedDocument` back into standards-compliant RSS 2.0 XML
 * so cold `POST /v1/feeds/subscriptions` requests that hit `feeds/rsshub-cache/v1/*.json`
 * can stage `feeds/rsshub-raw/v1/*.xml` for Django without waking `RssHubContainer`.
 */
export function serializeCanonicalFeedToRssXml(
  doc: CanonicalFeedDocument,
  canonicalFeedUrl: string
): string {
  const channelTitle = escapeXmlText((doc.title || canonicalFeedUrl).trim());
  const channelLink = escapeXmlText((doc.site_url || doc.base_url || "").trim());
  const channelDesc = escapeXmlText((doc.description || "").trim());
  const itemsXml = (doc.entries || [])
    .slice(0, 100)
    .map((entry) => {
      const title = escapeXmlText((entry.title || entry.url || "").trim());
      const link = escapeXmlText((entry.url || "").trim());
      const guid = escapeXmlText((entry.guid || entry.url || "").trim());
      const author = entry.primary_author || entry.authors?.[0] || "";
      const pubDateRaw = entry.published_at || entry.updated_at || "";
      const parsedPubMs = pubDateRaw ? Date.parse(pubDateRaw) : Number.NaN;
      const pubDateRfc = Number.isFinite(parsedPubMs) ? new Date(parsedPubMs).toUTCString() : "";
      const summary = (entry.summary_text || "").trim();
      const contentHtml = (entry.content_html || "").trim();
      const parts = [
        "    <item>",
        `      <title>${title}</title>`,
        link ? `      <link>${link}</link>` : "",
        guid ? `      <guid isPermaLink="false">${guid}</guid>` : "",
        author ? `      <author>${escapeXmlText(author)}</author>` : "",
        pubDateRfc ? `      <pubDate>${escapeXmlText(pubDateRfc)}</pubDate>` : "",
        summary ? `      <description>${escapeXmlText(summary)}</description>` : "",
        contentHtml
          ? `      <content:encoded>${escapeXmlText(contentHtml)}</content:encoded>`
          : "",
        "    </item>",
      ].filter(Boolean);
      return parts.join("\n");
    })
    .join("\n");

  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">',
    "  <channel>",
    `    <title>${channelTitle}</title>`,
    channelLink ? `    <link>${channelLink}</link>` : "",
    channelDesc ? `    <description>${channelDesc}</description>` : "",
    itemsXml,
    "  </channel>",
    "</rss>",
  ]
    .filter(Boolean)
    .join("\n");
}

export interface RawRssHubFetchPayload {
  status: number;
  body: string;
  contentType: string;
  etag: string | null;
  lastModified: string | null;
}

/**
 * Parses a raw RSSHub XML/Atom/JSON payload with canonical HTTPS origin resolution and
 * persists it to the shared R2 SWR preview cache (`feeds/rsshub-cache/v1/<sha256>.json`).
 * Returns `null` when the payload cannot be parsed as a valid feed document.
 */
export async function parseAndWriteRssHubFeedCache(
  route: ParsedRssHubRoute,
  rawResult: RawRssHubFetchPayload,
  env: FeedFetchEnv | undefined
): Promise<CachedRssHubFeedPayload | null> {
  // Derive canonical upstream HTTPS site_url BEFORE calling parseCanonicalFeed so
  // relative & protocol-relative URLs (e.g. //cdnfile.sspai.com/...) resolve to valid HTTPS.
  const rawHeaderSiteUrl = extractRawFeedSiteUrl(rawResult.body);
  const initialOrigin = resolveRssHubUpstreamOrigin(route.namespace, rawHeaderSiteUrl);
  const parseBaseUrl = initialOrigin.siteUrl || "https://example.invalid/";

  const parsedDoc = parseCanonicalFeed(rawResult.body, parseBaseUrl, {
    contentType: rawResult.contentType,
    maxEntries: 100,
  });
  if (!parsedDoc || (parsedDoc.entries.length === 0 && !parsedDoc.title)) {
    return null;
  }

  const finalOrigin = resolveRssHubUpstreamOrigin(
    route.namespace,
    parsedDoc.site_url || rawHeaderSiteUrl
  );
  const normalizedSiteUrl = finalOrigin.siteUrl;
  const canonicalDoc: CanonicalFeedDocument = {
    ...parsedDoc,
    feed_url: route.canonicalUrl,
    base_url: normalizedSiteUrl || parsedDoc.base_url,
    site_url: normalizedSiteUrl,
  };

  const cachedPayload: CachedRssHubFeedPayload = {
    cached_at: Date.now(),
    resolved_feed_url: route.canonicalUrl,
    site_url: normalizedSiteUrl,
    upstream_status: rawResult.status,
    etag: rawResult.etag,
    last_modified: rawResult.lastModified,
    document: canonicalDoc,
  };

  // Persist full parsed document (up to 100 entries) in R2 before returning
  // so subsequent preview & subscribe requests observe the refreshed cache immediately.
  await writeRssHubFeedCache(env, route.canonicalUrl, cachedPayload);
  return cachedPayload;
}

async function fetchAndCacheRssHubRoute(
  route: ParsedRssHubRoute,
  env: FeedFetchEnv | undefined
): Promise<RssHubLiveFetchResult> {
  try {
    // Fetch live XML/Atom/JSON from RssHubContainer or RSSHUB_BASE_URL.
    const rawResult = await fetchRawRssHubRoute(route, env);
    if (!rawResult.ok) {
      return {
        ok: false,
        status: rawResult.status,
        category: rawResult.category,
        message: rawResult.message,
        upstreamStatus: rawResult.upstreamStatus,
        retryAfterSeconds: rawResult.retryAfterSeconds,
      };
    }

    const cachedPayload = await parseAndWriteRssHubFeedCache(route, rawResult, env);
    if (!cachedPayload) {
      return {
        ok: false,
        status: 422,
        category: "parse_failed",
        message: "The RSSHub response could not be parsed as a valid RSS, Atom, or JSON Feed.",
        upstreamStatus: rawResult.status,
        retryAfterSeconds: null,
      };
    }

    return {
      ok: true,
      cachedPayload,
      contentType: rawResult.contentType,
    };
  } catch {
    return {
      ok: false,
      status: 503,
      category: "rsshub_unavailable",
      message: "RSSHub container is currently unavailable.",
      upstreamStatus: null,
      retryAfterSeconds: null,
    };
  }
}

function getOrStartRssHubRefresh(
  route: ParsedRssHubRoute,
  env: FeedFetchEnv | undefined,
  ctx: ExecutionContext | undefined
): Promise<RssHubLiveFetchResult> {
  return rssHubRefreshFlight.run(
    route.canonicalUrl,
    () => fetchAndCacheRssHubRoute(route, env),
    {
      ctx,
      onFollowerTimeout: () => fetchAndCacheRssHubRoute(route, env),
    }
  );
}

async function raceWithSoftTimeout<T>(
  promise: Promise<T>,
  softTimeoutMs: number
): Promise<T | typeof SOFT_TIMEOUT_SENTINEL> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<typeof SOFT_TIMEOUT_SENTINEL>((resolve) => {
    timer = setTimeout(() => resolve(SOFT_TIMEOUT_SENTINEL), softTimeoutMs);
  });
  try {
    return await Promise.race([promise, timeoutPromise]);
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }
}

async function resolveRssHubFeed(
  route: ParsedRssHubRoute,
  requestedUrl: string,
  maxEntries: number,
  env: FeedFetchEnv | undefined,
  ctx: ExecutionContext | undefined,
  requestId: string,
  startedAt: number,
  softTimeoutMs: number,
  discoveredVia?: "rsshub_radar"
): Promise<Response> {
  // 1. Check R2 parsed-feed cache (fresh <= 15m, stale-while-revalidate / stale-if-error <= 24h).
  const cached = await readRssHubFeedCache(env, route.canonicalUrl);
  if (cached?.freshness === "fresh") {
    return buildRssHubCachedSuccessResponse(
      cached.entry,
      requestedUrl,
      route.canonicalUrl,
      maxEntries,
      requestId,
      {
        discoveredVia,
        cacheStatus: "HIT",
      }
    );
  }

  // If no RSSHub transport is configured, serve stale cache if available or fail closed without
  // registering a single-flight refresh or extra ctx.waitUntil task.
  if (resolveRssHubTransport(env).kind === "none") {
    if (cached?.freshness === "stale") {
      return buildRssHubCachedSuccessResponse(
        cached.entry,
        requestedUrl,
        route.canonicalUrl,
        maxEntries,
        requestId,
        {
          discoveredVia,
          cacheStatus: "STALE",
        }
      );
    }
    recordFeedFetchFailure(env, ctx, {
      errorCode: "rsshub_unavailable",
      isRssHub: true,
      startedAt,
      upstreamStatus: null,
      httpStatus: 503,
      requestId,
      discoveredVia,
    });
    return errorJson(
      503,
      "rsshub_unavailable",
      "RSSHub feed transport is not configured in this environment.",
      requestId
    );
  }

  // 2. Stale cache (15m < age <= 24h): trigger single-flight live refresh (creator anchors
  //    ctx.waitUntil inside getOrStartRssHubRefresh) and race against a short soft timeout so
  //    cold-booting containers or transient upstream failures serve valid stale entries promptly
  //    while R2 refreshes cleanly in the background.
  if (cached?.freshness === "stale") {
    const refreshPromise = getOrStartRssHubRefresh(route, env, ctx);

    const raced = await raceWithSoftTimeout(refreshPromise, softTimeoutMs);
    if (raced !== SOFT_TIMEOUT_SENTINEL && raced.ok) {
      return buildRssHubCachedSuccessResponse(
        raced.cachedPayload,
        requestedUrl,
        route.canonicalUrl,
        maxEntries,
        requestId,
        {
          discoveredVia,
          cacheStatus: "MISS",
          contentType: raced.contentType,
        }
      );
    }

    return buildRssHubCachedSuccessResponse(
      cached.entry,
      requestedUrl,
      route.canonicalUrl,
      maxEntries,
      requestId,
      {
        discoveredVia,
        cacheStatus: "STALE",
      }
    );
  }

  // 3. Cold miss or expired (> 24h): wait the full RSSHUB_FETCH_TIMEOUT_MS so first-time subscribes
  //    succeed cleanly and genuine uncached failures return honest errors + telemetry.
  const liveResult = await getOrStartRssHubRefresh(route, env, ctx);
  if (!liveResult.ok) {
    recordFeedFetchFailure(env, ctx, {
      errorCode: liveResult.category,
      isRssHub: true,
      startedAt,
      upstreamStatus: liveResult.upstreamStatus,
      httpStatus: liveResult.status,
      requestId,
      discoveredVia,
    });
    return errorJson(liveResult.status, liveResult.category, liveResult.message, requestId, {
      upstreamStatus: liveResult.upstreamStatus,
      retryAfterSeconds: liveResult.retryAfterSeconds,
    });
  }

  return buildRssHubCachedSuccessResponse(
    liveResult.cachedPayload,
    requestedUrl,
    route.canonicalUrl,
    maxEntries,
    requestId,
    {
      discoveredVia,
      cacheStatus: "MISS",
      contentType: liveResult.contentType,
    }
  );
}

async function discoverRssHubRadarFallbackRoute(
  targetUrl: string,
  env: FeedFetchEnv | undefined
): Promise<ParsedRssHubRoute | null> {
  const transport = resolveRssHubTransport(env);
  if (transport.kind === "none") return null;

  // 1. Check R2-cached Radar rules (loadRssHubRadarRules checks 24h R2 cache first).
  try {
    const radarRules = await loadRssHubRadarRules(env);
    if (radarRules) {
      const matchedPath = matchRssHubRadarRoute(radarRules, targetUrl);
      if (matchedPath && !(transport.kind === "container" && isRssHubContainerUnsupportedSocialRoute(matchedPath))) {
        const rsshubUrl = normalizeRssHubRoutePathToUrl(matchedPath);
        const parsed = parseSafeRssHubUrl(rsshubUrl);
        if (parsed) return parsed;
      }
    }
  } catch {
    // Non-fatal: fall back to protocol-level platform rules
  }

  // 2. Protocol-adapter fallbacks for standard platforms (YouTube, GitHub, Telegram, Bilibili, Reddit, Medium).
  const protocolMatches = matchProtocolRssHubRoutes(targetUrl);
  for (const match of protocolMatches) {
    if (match.transport !== "rsshub") continue;
    const parsed = parseSafeRssHubUrl(match.feedUrl);
    if (parsed && !(transport.kind === "container" && isRssHubContainerUnsupportedSocialRoute(parsed.routePath))) {
      return parsed;
    }
  }

  return null;
}

/**
 * `POST /v1/feeds/fetch` — Canonical free-only Edge RSS/Atom/RDF/JSON Feed & RSSHub fetcher & parser.
 */
export async function handleFeedFetch(
  request: Request,
  env?: FeedFetchEnv,
  ctx?: ExecutionContext,
  options?: HandleFeedFetchOptions
): Promise<Response> {
  const startedAt = Date.now();
  const requestId = resolveSafeRequestId(request);
  const softTimeoutMs =
    typeof options?.staleRevalidateSoftTimeoutMs === "number" &&
    Number.isFinite(options.staleRevalidateSoftTimeoutMs) &&
    options.staleRevalidateSoftTimeoutMs >= 0
      ? options.staleRevalidateSoftTimeoutMs
      : RSSHUB_STALE_REVALIDATE_SOFT_TIMEOUT_MS;
  const fail = (
    status: number,
    category: FeedFetchErrorCategory,
    message: string,
    options: { isRssHub?: boolean; upstreamStatus?: number | null; retryAfterSeconds?: number | null } = {}
  ): Response => {
    recordFeedFetchFailure(env, ctx, {
      errorCode: category,
      isRssHub: Boolean(options.isRssHub),
      startedAt,
      upstreamStatus: options.upstreamStatus ?? null,
      httpStatus: status,
      requestId,
    });
    return errorJson(status, category, message, requestId, {
      upstreamStatus: options.upstreamStatus,
      retryAfterSeconds: options.retryAfterSeconds,
    });
  };

  let rawBody: Record<string, unknown>;
  try {
    rawBody = (await request.json()) as Record<string, unknown>;
  } catch {
    return fail(400, "invalid_url", "Request body must be valid JSON.");
  }

  const rawUrl = typeof rawBody.url === "string" ? rawBody.url.trim() : "";
  if (!rawUrl) {
    return fail(422, "invalid_url", "A valid http(s) or rsshub:// feed URL is required.");
  }

  const maxEntriesRaw = typeof rawBody.max_entries === "number" ? rawBody.max_entries : 20;
  const maxEntries = Math.max(1, Math.min(100, Math.floor(maxEntriesRaw)));

  // Path 1: `rsshub://<namespace>/<path>`
  if (isRssHubUrl(rawUrl)) {
    const parsedRoute = parseSafeRssHubUrl(rawUrl);
    if (!parsedRoute) {
      return fail(
        422,
        "invalid_url",
        "Invalid or disallowed rsshub:// route. Use rsshub://<namespace>/<path>.",
        { isRssHub: true }
      );
    }
    return resolveRssHubFeed(parsedRoute, rawUrl, maxEntries, env, ctx, requestId, startedAt, softTimeoutMs);
  }

  try {
    const u = new URL(rawUrl);
    if (u.protocol !== "http:" && u.protocol !== "https:") {
      return fail(422, "invalid_url", "Feed URL must use http, https, or rsshub.");
    }
  } catch {
    return fail(422, "invalid_url", "Feed URL is malformed.");
  }

  if (!isSafePublicHttpUrl(rawUrl)) {
    return fail(422, "unsafe_url", "Private, loopback, or internal addresses are blocked.");
  }

  const etag = typeof rawBody.etag === "string" && rawBody.etag.trim() ? rawBody.etag.trim() : null;
  const lastModified =
    typeof rawBody.last_modified === "string" && rawBody.last_modified.trim()
      ? rawBody.last_modified.trim()
      : null;
  const allowDiscover = rawBody.discover !== false;

  const initial = await fetchUpstreamFeedUrl(rawUrl, {
    etag,
    lastModified,
    timeoutMs: FEED_FETCH_TIMEOUT_MS,
  });

  if (initial.status === 304) {
    const payload: EdgeFeedFetchResponse = {
      contract_version: FEED_FETCH_CONTRACT_VERSION,
      status: "not_modified",
      not_modified: true,
      parser_version: FEED_PARSER_VERSION,
      content_version: 1,
      format: null,
      feed_url: rawUrl,
      resolved_feed_url: initial.finalUrl,
      site_url: null,
      title: null,
      description: null,
      avatar_url: null,
      author_name: null,
      distinct_authors: [],
      etag: initial.etag || etag,
      last_modified: initial.lastModified || lastModified,
      upstream_status: 304,
      fetched_at: new Date().toISOString(),
      request_id: requestId,
      entries: [],
    };
    return Response.json(payload, {
      status: 200,
      headers: {
        "Cache-Control": "no-store",
        "X-Request-Id": requestId,
      },
    });
  }

  if (!initial.ok) {
    const cat = initial.errorCategory || "network";
    const status = cat === "unsafe_url" ? 422 : cat === "http_429" ? 429 : cat === "timeout" ? 504 : 502;
    return fail(status, cat, initial.errorMessage || "Failed to fetch feed.", {
      upstreamStatus: initial.status || null,
      retryAfterSeconds: initial.retryAfterSeconds,
    });
  }

  const directParsed = parseCanonicalFeed(initial.body, initial.finalUrl, {
    contentType: initial.contentType,
    maxEntries,
  });
  if (directParsed && (directParsed.entries.length > 0 || directParsed.title)) {
    return buildSuccessResponse(directParsed, rawUrl, initial.finalUrl, initial, requestId);
  }

  const looksHtml =
    initial.contentType.toLowerCase().includes("text/html") ||
    /^\s*(?:<!doctype\s+html\b|<html\b)/i.test(initial.body.slice(0, 1024));

  if (allowDiscover && looksHtml) {
    const candidates = discoverAlternateFeedUrlsFromHtml(initial.body, initial.finalUrl);
    for (const candidateUrl of candidates) {
      if (!isSafePublicHttpUrl(candidateUrl)) continue;
      const probe = await fetchUpstreamFeedUrl(candidateUrl, {
        timeoutMs: FEED_DISCOVERY_CANDIDATE_TIMEOUT_MS,
      });
      if (!probe.ok || probe.status === 304) continue;
      const parsed = parseCanonicalFeed(probe.body, probe.finalUrl, {
        contentType: probe.contentType,
        maxEntries,
      });
      if (parsed && (parsed.entries.length > 0 || parsed.title)) {
        return buildSuccessResponse(parsed, rawUrl, probe.finalUrl, probe, requestId);
      }
    }

    // Step 3: Zero-wake R2 Radar + protocol-adapter fallback when HTML has no native <link rel="alternate">.
    const radarRoute = await discoverRssHubRadarFallbackRoute(initial.finalUrl, env);
    if (radarRoute) {
      return resolveRssHubFeed(
        radarRoute,
        rawUrl,
        maxEntries,
        env,
        ctx,
        requestId,
        startedAt,
        softTimeoutMs,
        "rsshub_radar"
      );
    }

    return fail(
      422,
      "no_feed_found",
      "No valid RSS, Atom, or JSON Feed was found at this website.",
      { upstreamStatus: initial.status }
    );
  }

  return fail(
    422,
    "parse_failed",
    "The response could not be parsed as a valid RSS, Atom, or JSON Feed.",
    { upstreamStatus: initial.status }
  );
}
