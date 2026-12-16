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

export const FEED_FETCH_CONTRACT_VERSION = 1 as const;
const FEED_FETCH_TIMEOUT_MS = 12_000;
const FEED_DISCOVERY_CANDIDATE_TIMEOUT_MS = 8_000;
const MAX_DISCOVERY_CANDIDATES = 4;
const MAX_FEED_BODY_BYTES = 4 * 1024 * 1024;
const READERPOD_FEED_UA = "ReaderPod/1.0 (+https://getreaderpod.app)";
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
  | "payload_too_large";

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

export interface FeedFetchEnv {}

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
  requestId: string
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
    site_url: doc.site_url,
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
    entries: doc.entries.map(mapCanonicalEntry),
  };
  return Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": "private, max-age=60",
      "X-Request-Id": requestId,
    },
  });
}

/**
 * `POST /v1/feeds/fetch` — Canonical free-only Edge RSS/Atom/RDF/JSON Feed fetcher & parser.
 */
export async function handleFeedFetch(
  request: Request,
  _env?: FeedFetchEnv,
  _ctx?: ExecutionContext
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);

  let rawBody: Record<string, unknown>;
  try {
    rawBody = (await request.json()) as Record<string, unknown>;
  } catch {
    return errorJson(400, "invalid_url", "Request body must be valid JSON.", requestId);
  }

  const rawUrl = typeof rawBody.url === "string" ? rawBody.url.trim() : "";
  if (!rawUrl) {
    return errorJson(422, "invalid_url", "A valid http(s) feed URL is required.", requestId);
  }
  try {
    const u = new URL(rawUrl);
    if (u.protocol !== "http:" && u.protocol !== "https:") {
      return errorJson(422, "invalid_url", "Feed URL must use http or https.", requestId);
    }
  } catch {
    return errorJson(422, "invalid_url", "Feed URL is malformed.", requestId);
  }

  if (!isSafePublicHttpUrl(rawUrl)) {
    return errorJson(422, "unsafe_url", "Private, loopback, or internal addresses are blocked.", requestId);
  }

  const maxEntriesRaw = typeof rawBody.max_entries === "number" ? rawBody.max_entries : 20;
  const maxEntries = Math.max(1, Math.min(100, Math.floor(maxEntriesRaw)));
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
    return errorJson(status, cat, initial.errorMessage || "Failed to fetch feed.", requestId, {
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
    return errorJson(
      422,
      "no_feed_found",
      "No valid RSS, Atom, or JSON Feed was found at this website.",
      requestId,
      { upstreamStatus: initial.status }
    );
  }

  return errorJson(
    422,
    "parse_failed",
    "The response could not be parsed as a valid RSS, Atom, or JSON Feed.",
    requestId,
    { upstreamStatus: initial.status }
  );
}
