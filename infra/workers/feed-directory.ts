/**
 * ReaderPod Multi-Language Feed Directory & Unified Feed Resolver
 * (`GET /v1/feeds/directory` and `POST /v1/feeds/resolve`)
 *
 * Single Source of Truth (SSOT):
 * - Imports `shared/feed-directory-v1.json` directly (exact parity with bundled iOS fallback).
 * - Free-only: zero paid APIs, zero LLM calls, zero Firecrawl calls.
 * - Multi-language BCP-47 filtering (`langs=zh-Hans,en` or `all`), category filtering, and search.
 * - `POST /v1/feeds/resolve` auto-classifies `rsshub://`, `http(s)://` / domain, or keyword queries,
 *   returning native `<link rel="alternate">` feeds, R2-cached RSSHub Radar routes, protocol routes,
 *   and SSOT directory matches without waking `RssHubContainer` unnecessarily.
 */

import rawFeedDirectory from "../../shared/feed-directory-v1.json" with { type: "json" };
import {
  loadRssHubRadarRules,
  matchRssHubRadarRoute,
  resolveRssHubTransport,
  type RssHubEnv,
  type RssHubRadarRulesMap,
} from "./author-rsshub";
import { discoverAlternateFeedUrlsFromHtml, resolveSafeRequestId } from "./feed-fetch";
import { isSafePublicHttpUrl, parseCanonicalFeed, stripHtmlToPlainText } from "./feed-parser";
import {
  isRssHubUrl,
  matchProtocolRssHubRoutes,
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
} from "./rsshub-route";

export const FEED_DIRECTORY_CONTRACT_VERSION = 1 as const;
const DEFAULT_DIRECTORY_LIMIT = 60;
const MAX_DIRECTORY_LIMIT = 200;
const RESOLVE_FETCH_TIMEOUT_MS = 8_000;
const RESOLVE_MAX_HTML_BYTES = 512 * 1024;
const READERPOD_DIRECTORY_UA = "ReaderPod/1.0 (+https://getreaderpod.app)";

export type FeedSourceKind = "feed" | "writer" | "newsletter" | "podcast" | "video" | "channel";
export type FeedTransportKind = "direct_rss" | "rsshub";
export type FeedResolveQueryKind = "rsshub" | "url" | "keyword";

export interface FeedDirectoryItemDTO {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url: string | null;
  site_url: string;
  site_domain: string;
  language: string;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  featured_rank: number;
  subscriber_count: number | null;
}

export interface PlatformRouteBuilderDTO {
  id: string;
  platform: string;
  icon: string;
  placeholder: string;
  example: string;
  hint: string;
  route_template: string;
  site_domain: string;
  languages: string[];
}

export interface FeedDirectoryDocument {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  items: FeedDirectoryItemDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface FeedDirectoryLanguageCountDTO {
  code: string;
  count: number;
}

export interface FeedDirectoryResponseDTO {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  capabilities: {
    rsshub_enabled: boolean;
  };
  available_languages: FeedDirectoryLanguageCountDTO[];
  available_categories: string[];
  items: FeedDirectoryItemDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface FeedResolveCandidateDTO {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url?: string | null;
  site_url: string;
  site_domain: string;
  language?: string | null;
  categories: string[];
  source_kind: FeedSourceKind;
  transport: FeedTransportKind;
  discovered_via: string;
}

export interface FeedResolveResponseDTO {
  contract_version: typeof FEED_DIRECTORY_CONTRACT_VERSION;
  query_kind: FeedResolveQueryKind;
  candidates: FeedResolveCandidateDTO[];
  route_builders: PlatformRouteBuilderDTO[];
}

export interface FeedDirectoryEnv extends RssHubEnv {}

const DIRECTORY_DATA = rawFeedDirectory as FeedDirectoryDocument;

export function getFeedDirectoryDocument(): FeedDirectoryDocument {
  return DIRECTORY_DATA;
}

export function isRssHubEnabled(env?: FeedDirectoryEnv): boolean {
  return resolveRssHubTransport(env).kind !== "none";
}

function normalizeLanguageCode(raw: string): string {
  const cleaned = raw.trim().replace(/_/g, "-");
  if (!cleaned) return "";
  const lower = cleaned.toLowerCase();
  if (lower === "all" || lower === "*") return "all";
  if (lower === "zh" || lower === "zh-cn" || lower === "zh-sg" || lower === "zh-hans" || lower === "cmn") {
    return "zh-Hans";
  }
  if (lower === "zh-tw" || lower === "zh-hk" || lower === "zh-mo" || lower === "zh-hant") {
    return "zh-Hant";
  }
  if (lower.startsWith("en-")) return "en";
  if (lower.startsWith("ja-")) return "ja";
  if (lower.startsWith("ko-")) return "ko";
  if (lower.startsWith("es-")) return "es";
  if (lower.startsWith("fr-")) return "fr";
  if (lower.startsWith("de-")) return "de";
  if (lower.startsWith("pt-")) return "pt";
  if (lower.startsWith("ru-")) return "ru";
  if (lower.startsWith("ar-")) return "ar";
  const parts = cleaned.split("-");
  if (parts.length === 1) return parts[0].toLowerCase();
  return `${parts[0].toLowerCase()}-${parts.slice(1).join("-")}`;
}

function parseLanguageFilter(raw: string | string[] | null | undefined): string[] | null {
  const tokens: string[] = [];
  if (Array.isArray(raw)) {
    for (const part of raw) {
      if (typeof part === "string") {
        tokens.push(...part.split(","));
      }
    }
  } else if (typeof raw === "string") {
    tokens.push(...raw.split(","));
  }
  const normalized: string[] = [];
  const seen = new Set<string>();
  for (const token of tokens) {
    const code = normalizeLanguageCode(token);
    if (!code) continue;
    if (code === "all") return null;
    const key = code.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    normalized.push(code);
  }
  return normalized.length > 0 ? normalized : null;
}

function computeAvailableLanguages(items: FeedDirectoryItemDTO[]): FeedDirectoryLanguageCountDTO[] {
  const counts = new Map<string, number>();
  for (const item of items) {
    counts.set(item.language, (counts.get(item.language) || 0) + 1);
  }
  return Array.from(counts.entries()).map(([code, count]) => ({ code, count }));
}

function computeAvailableCategories(items: FeedDirectoryItemDTO[]): string[] {
  const preferredOrder = [
    "trending",
    "tech",
    "engineering",
    "science",
    "finance",
    "design",
    "news",
    "culture",
    "channels",
    "writers",
  ];
  const present = new Set<string>();
  for (const item of items) {
    for (const cat of item.categories) {
      present.add(cat);
    }
  }
  const ordered = preferredOrder.filter((cat) => present.has(cat));
  for (const cat of present) {
    if (!ordered.includes(cat)) ordered.push(cat);
  }
  return ordered;
}

function matchesSearchQuery(item: FeedDirectoryItemDTO, queryLower: string): boolean {
  if (!queryLower) return true;
  if (item.title.toLowerCase().includes(queryLower)) return true;
  if (item.subtitle.toLowerCase().includes(queryLower)) return true;
  if (item.site_domain.toLowerCase().includes(queryLower)) return true;
  if (item.feed_url.toLowerCase().includes(queryLower)) return true;
  if (item.site_url.toLowerCase().includes(queryLower)) return true;
  if (item.id.toLowerCase().includes(queryLower)) return true;
  if (item.categories.some((c) => c.toLowerCase().includes(queryLower))) return true;
  return false;
}

function filterRouteBuilders(
  builders: PlatformRouteBuilderDTO[],
  langs: string[] | null,
  queryLower: string
): PlatformRouteBuilderDTO[] {
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
  return builders.filter((builder) => {
    if (langSet && builder.languages.length > 0) {
      const hasLang = builder.languages.some((l) => langSet.has(l.toLowerCase()));
      if (!hasLang) return false;
    }
    if (queryLower) {
      return (
        builder.platform.toLowerCase().includes(queryLower) ||
        builder.site_domain.toLowerCase().includes(queryLower) ||
        builder.route_template.toLowerCase().includes(queryLower) ||
        builder.hint.toLowerCase().includes(queryLower) ||
        builder.id.toLowerCase().includes(queryLower)
      );
    }
    return true;
  });
}

function sortDirectoryItems(
  items: FeedDirectoryItemDTO[],
  langs: string[] | null
): FeedDirectoryItemDTO[] {
  const langOrder = new Map<string, number>();
  if (langs) {
    langs.forEach((code, idx) => langOrder.set(code.toLowerCase(), idx));
  }
  return [...items].sort((a, b) => {
    if (a.featured_rank !== b.featured_rank) {
      return a.featured_rank - b.featured_rank;
    }
    if (langOrder.size > 0) {
      const aLangIdx = langOrder.get(a.language.toLowerCase()) ?? Number.MAX_SAFE_INTEGER;
      const bLangIdx = langOrder.get(b.language.toLowerCase()) ?? Number.MAX_SAFE_INTEGER;
      if (aLangIdx !== bLangIdx) return aLangIdx - bLangIdx;
    }
    return a.id.localeCompare(b.id);
  });
}

/**
 * `GET /v1/feeds/directory?langs=...&category=...&q=...&limit=...`
 */
export async function handleFeedDirectoryGet(
  request: Request,
  env?: FeedDirectoryEnv
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);
  const url = new URL(request.url);
  const langs = parseLanguageFilter(url.searchParams.get("langs"));
  const rawCategory = (url.searchParams.get("category") || "").trim().toLowerCase();
  const category = rawCategory && rawCategory !== "all" ? rawCategory : null;
  const queryLower = (url.searchParams.get("q") || "").trim().toLowerCase();
  const limitRaw = Number.parseInt(url.searchParams.get("limit") || "", 10);
  const limit = Number.isFinite(limitRaw)
    ? Math.max(1, Math.min(MAX_DIRECTORY_LIMIT, limitRaw))
    : DEFAULT_DIRECTORY_LIMIT;

  const allItems = DIRECTORY_DATA.items;
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;

  let filtered = allItems.filter((item) => {
    if (langSet && !langSet.has(item.language.toLowerCase())) return false;
    if (category && !item.categories.some((c) => c.toLowerCase() === category)) return false;
    if (queryLower && !matchesSearchQuery(item, queryLower)) return false;
    return true;
  });

  filtered = sortDirectoryItems(filtered, langs).slice(0, limit);
  const builders = filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, queryLower);

  const payload: FeedDirectoryResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    capabilities: {
      rsshub_enabled: isRssHubEnabled(env),
    },
    available_languages: computeAvailableLanguages(allItems),
    available_categories: computeAvailableCategories(allItems),
    items: filtered,
    route_builders: builders,
  };

  return Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": "public, max-age=300",
      "X-Request-Id": requestId,
    },
  });
}

function classifyResolveInput(rawInput: string): {
  queryKind: FeedResolveQueryKind;
  normalizedUrl: string | null;
} {
  const trimmed = rawInput.trim();
  if (isRssHubUrl(trimmed)) {
    return { queryKind: "rsshub", normalizedUrl: trimmed };
  }
  if (/^https?:\/\//i.test(trimmed)) {
    return { queryKind: "url", normalizedUrl: trimmed };
  }
  // Bare domain or host/path without whitespace (e.g. `sspai.com`, `youtube.com/@3blue1brown`, `t.me/durov`)
  if (!/\s/.test(trimmed) && /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9-]+)+(?:\/.*)?$/i.test(trimmed)) {
    return { queryKind: "url", normalizedUrl: `https://${trimmed}` };
  }
  return { queryKind: "keyword", normalizedUrl: null };
}

function extractHtmlTitle(html: string): string | null {
  const match = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(html.slice(0, 65_536));
  if (!match?.[1]) return null;
  const cleaned = stripHtmlToPlainText(match[1]);
  return cleaned ? cleaned.slice(0, 140) : null;
}

function matchAllRadarRoutesForUrl(
  rules: RssHubRadarRulesMap,
  targetUrl: string
): Array<{ title: string; routePath: string; canonicalUrl: string }> {
  const out: Array<{ title: string; routePath: string; canonicalUrl: string }> = [];
  const seen = new Set<string>();

  const primary = matchRssHubRadarRoute(rules, targetUrl);
  if (primary) {
    const canonical = normalizeRssHubRoutePathToUrl(primary);
    if (canonical && !seen.has(canonical.toLowerCase())) {
      seen.add(canonical.toLowerCase());
      out.push({ title: primary, routePath: primary, canonicalUrl: canonical });
    }
  }

  let parsed: URL;
  try {
    parsed = new URL(targetUrl);
  } catch {
    return out;
  }
  const host = parsed.hostname.toLowerCase();
  const hostParts = host.split(".");
  if (hostParts.length < 2) return out;
  const apex2 = hostParts.slice(-2).join(".");
  const sub2 = hostParts.length > 2 ? hostParts.slice(0, -2).join(".") : ".";
  const domainEntry = rules[apex2];
  if (!domainEntry || typeof domainEntry !== "object") return out;

  const siteLabel = typeof domainEntry._name === "string" && domainEntry._name.trim() ? domainEntry._name.trim() : apex2;
  const ruleLists = [
    ...(Array.isArray(domainEntry[sub2]) ? [domainEntry[sub2]] : []),
    ...(sub2 !== "." && Array.isArray(domainEntry["."]) ? [domainEntry["."]] : []),
  ];

  for (const list of ruleLists) {
    for (const rule of list) {
      if (!rule || typeof rule.target !== "string" || !Array.isArray(rule.source)) continue;
      // Match single-rule helper by testing a synthetic 1-rule map so we reuse the exact matcher.
      const singleMatched = matchRssHubRadarRoute(
        { [apex2]: { _name: siteLabel, [sub2]: [rule], ".": [rule] } },
        targetUrl
      );
      if (!singleMatched) continue;
      const canonical = normalizeRssHubRoutePathToUrl(singleMatched);
      if (!canonical || seen.has(canonical.toLowerCase())) continue;
      seen.add(canonical.toLowerCase());
      const title =
        typeof rule.title === "string" && rule.title.trim()
          ? `${siteLabel} · ${rule.title.trim()}`
          : `${siteLabel} (${singleMatched})`;
      out.push({ title, routePath: singleMatched, canonicalUrl: canonical });
    }
  }
  return out;
}

function directoryItemToCandidate(
  item: FeedDirectoryItemDTO,
  discoveredVia: string
): FeedResolveCandidateDTO {
  return {
    id: item.id,
    title: item.title,
    subtitle: item.subtitle,
    feed_url: item.feed_url,
    fallback_feed_url: item.fallback_feed_url,
    site_url: item.site_url,
    site_domain: item.site_domain,
    language: item.language,
    categories: item.categories,
    source_kind: item.source_kind,
    transport: item.transport,
    discovered_via: discoveredVia,
  };
}

/**
 * `POST /v1/feeds/resolve` — Unified auto-classifying feed resolver (`rsshub://` | URL | keyword).
 */
export async function handleFeedResolvePost(
  request: Request,
  env?: FeedDirectoryEnv
): Promise<Response> {
  const requestId = resolveSafeRequestId(request);

  let rawBody: Record<string, unknown>;
  try {
    rawBody = (await request.json()) as Record<string, unknown>;
  } catch {
    return Response.json(
      { code: "invalid_request", message: "Request body must be valid JSON.", request_id: requestId },
      { status: 400, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
    );
  }

  const rawInput = typeof rawBody.input === "string" ? rawBody.input.trim() : "";
  if (!rawInput) {
    return Response.json(
      { code: "invalid_input", message: "Field `input` is required.", request_id: requestId },
      { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
    );
  }

  const langs = parseLanguageFilter(Array.isArray(rawBody.langs) ? (rawBody.langs as string[]) : null);
  const { queryKind, normalizedUrl } = classifyResolveInput(rawInput);
  const candidates: FeedResolveCandidateDTO[] = [];
  const seenFeedUrls = new Set<string>();
  const rsshubEnabled = isRssHubEnabled(env);

  const pushCandidate = (candidate: FeedResolveCandidateDTO) => {
    const key = candidate.feed_url.toLowerCase();
    if (seenFeedUrls.has(key)) return;
    seenFeedUrls.add(key);
    candidates.push(candidate);
  };

  // 1. Direct `rsshub://<namespace>/<path>`
  if (queryKind === "rsshub") {
    const parsedRoute = parseSafeRssHubUrl(rawInput);
    if (!parsedRoute) {
      return Response.json(
        {
          code: "invalid_rsshub_route",
          message: "Invalid or disallowed rsshub:// route. Use rsshub://<namespace>/<path>.",
          request_id: requestId,
        },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }

    const existingDirectoryMatch = DIRECTORY_DATA.items.find(
      (item) => item.feed_url.toLowerCase() === parsedRoute.canonicalUrl.toLowerCase()
    );
    if (existingDirectoryMatch) {
      pushCandidate(directoryItemToCandidate(existingDirectoryMatch, "directory"));
    } else {
      const origin = resolveRssHubUpstreamOrigin(parsedRoute.namespace, null);
      pushCandidate({
        id: `rsshub-${parsedRoute.namespace}-${parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "")}`,
        title: `${parsedRoute.namespace} · ${parsedRoute.routePath}`,
        subtitle: parsedRoute.canonicalUrl,
        feed_url: parsedRoute.canonicalUrl,
        fallback_feed_url: null,
        site_url: origin.siteUrl || `https://${parsedRoute.namespace}.com/`,
        site_domain: origin.siteDomain || parsedRoute.namespace,
        language: null,
        categories: [],
        source_kind: "channel",
        transport: "rsshub",
        discovered_via: "rsshub_direct",
      });
    }

    const payload: FeedResolveResponseDTO = {
      contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
      query_kind: "rsshub",
      candidates,
      route_builders: filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, parsedRoute.namespace),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 2. Website URL or direct feed URL (or bare domain)
  if (queryKind === "url" && normalizedUrl) {
    if (!isSafePublicHttpUrl(normalizedUrl)) {
      return Response.json(
        {
          code: "unsafe_url",
          message: "Private, loopback, or internal addresses are blocked.",
          request_id: requestId,
        },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }

    let parsedUrl: URL;
    try {
      parsedUrl = new URL(normalizedUrl);
    } catch {
      return Response.json(
        { code: "invalid_url", message: "URL is malformed.", request_id: requestId },
        { status: 422, headers: { "Cache-Control": "no-store", "X-Request-Id": requestId } }
      );
    }
    const targetDomain = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");

    // 2a. Curated SSOT matches for the same domain (surfaces curated RSSHub upgrades like sspai.com -> rsshub://sspai/index)
    for (const item of DIRECTORY_DATA.items) {
      const itemDomain = item.site_domain.toLowerCase().replace(/^www\./, "");
      if (itemDomain === targetDomain || targetDomain.endsWith(`.${itemDomain}`)) {
        pushCandidate(directoryItemToCandidate(item, "directory"));
      }
    }

    // 2b. Protocol-level routes (YouTube @handle, GitHub repo/trending, Telegram, Bilibili, Reddit, Substack)
    for (const proto of matchProtocolRssHubRoutes(normalizedUrl)) {
      pushCandidate({
        id: `proto-${proto.feedUrl.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase()}`,
        title: proto.title,
        subtitle: proto.subtitle,
        feed_url: proto.feedUrl,
        fallback_feed_url: null,
        site_url: proto.siteUrl,
        site_domain: proto.siteDomain,
        language: null,
        categories: [],
        source_kind: proto.sourceKind,
        transport: proto.transport,
        discovered_via: proto.transport === "rsshub" ? "rsshub_radar" : "protocol_rule",
      });
    }

    // 2c. R2-cached Radar rules (only when RSSHub transport is configured)
    if (rsshubEnabled) {
      try {
        const rules = await loadRssHubRadarRules(env);
        if (rules) {
          for (const radarMatch of matchAllRadarRoutesForUrl(rules, normalizedUrl)) {
            const parsedRoute = parseSafeRssHubUrl(radarMatch.canonicalUrl);
            if (!parsedRoute) continue;
            const origin = resolveRssHubUpstreamOrigin(parsedRoute.namespace, normalizedUrl);
            pushCandidate({
              id: `radar-${parsedRoute.namespace}-${parsedRoute.routePath.replace(/[^a-z0-9]+/gi, "-").replace(/^-|-$/g, "").toLowerCase()}`,
              title: radarMatch.title,
              subtitle: parsedRoute.canonicalUrl,
              feed_url: parsedRoute.canonicalUrl,
              fallback_feed_url: null,
              site_url: origin.siteUrl || normalizedUrl,
              site_domain: origin.siteDomain || targetDomain,
              language: null,
              categories: [],
              source_kind: "feed",
              transport: "rsshub",
              discovered_via: "rsshub_radar",
            });
          }
        }
      } catch {
        // Non-fatal: continue to native HTTP probe
      }
    }

    // 2d. Direct HTTP probe (direct feed parse OR HTML `<link rel="alternate">` discovery)
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), RESOLVE_FETCH_TIMEOUT_MS);
    try {
      const resp = await fetch(normalizedUrl, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: {
          "User-Agent": READERPOD_DIRECTORY_UA,
          Accept:
            "application/atom+xml, application/rss+xml, application/feed+json, application/xml, text/xml;q=0.9, text/html;q=0.8, */*;q=0.7",
        },
      });
      const finalUrl = resp.url || normalizedUrl;
      if (resp.ok && isSafePublicHttpUrl(finalUrl)) {
        const contentType = resp.headers.get("Content-Type") || "";
        const rawText = (await resp.text()).slice(0, RESOLVE_MAX_HTML_BYTES);
        const directFeed = parseCanonicalFeed(rawText, finalUrl, { contentType, maxEntries: 3 });
        if (directFeed && (directFeed.entries.length > 0 || directFeed.title)) {
          const siteUrl = directFeed.site_url || new URL(finalUrl).origin;
          const siteDomain = new URL(siteUrl).hostname.toLowerCase().replace(/^www\./, "");
          pushCandidate({
            id: `direct-${siteDomain}-${finalUrl.replace(/[^a-z0-9]+/gi, "-").slice(-32).toLowerCase()}`,
            title: directFeed.title || siteDomain,
            subtitle: directFeed.description || finalUrl,
            feed_url: finalUrl,
            fallback_feed_url: null,
            site_url: siteUrl,
            site_domain: siteDomain,
            language: null,
            categories: [],
            source_kind: "feed",
            transport: "direct_rss",
            discovered_via: "direct_feed",
          });
        } else {
          const pageTitle = extractHtmlTitle(rawText) || targetDomain;
          const alternates = discoverAlternateFeedUrlsFromHtml(rawText, finalUrl);
          for (const altUrl of alternates) {
            if (!isSafePublicHttpUrl(altUrl)) continue;
            pushCandidate({
              id: `alt-${targetDomain}-${altUrl.replace(/[^a-z0-9]+/gi, "-").slice(-32).toLowerCase()}`,
              title: pageTitle,
              subtitle: altUrl,
              feed_url: altUrl,
              fallback_feed_url: null,
              site_url: new URL(finalUrl).origin,
              site_domain: targetDomain,
              language: null,
              categories: [],
              source_kind: "feed",
              transport: "direct_rss",
              discovered_via: "html_alternate",
            });
          }
        }
      } else {
        await resp.body?.cancel().catch(() => {});
      }
    } catch {
      // Network probe failed; return any directory/protocol/radar candidates already gathered.
    } finally {
      clearTimeout(timer);
    }

    const payload: FeedResolveResponseDTO = {
      contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
      query_kind: "url",
      candidates,
      route_builders: filterRouteBuilders(DIRECTORY_DATA.route_builders, langs, targetDomain),
    };
    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
    });
  }

  // 3. Keyword search across SSOT directory + platform route builders
  const queryLower = rawInput.toLowerCase();
  const langSet = langs ? new Set(langs.map((l) => l.toLowerCase())) : null;
  const matchedItems = sortDirectoryItems(
    DIRECTORY_DATA.items.filter((item) => matchesSearchQuery(item, queryLower)),
    langs
  );
  // Prioritize selected languages first, then include cross-language exact matches so search stays helpful
  const preferredLangMatches = langSet
    ? matchedItems.filter((item) => langSet.has(item.language.toLowerCase()))
    : matchedItems;
  const otherLangMatches = langSet
    ? matchedItems.filter((item) => !langSet.has(item.language.toLowerCase()))
    : [];

  for (const item of [...preferredLangMatches, ...otherLangMatches].slice(0, 30)) {
    pushCandidate(directoryItemToCandidate(item, "directory"));
  }

  const matchedBuilders = filterRouteBuilders(DIRECTORY_DATA.route_builders, null, queryLower);
  const payload: FeedResolveResponseDTO = {
    contract_version: FEED_DIRECTORY_CONTRACT_VERSION,
    query_kind: "keyword",
    candidates,
    route_builders: matchedBuilders,
  };

  return Response.json(payload, {
    status: 200,
    headers: { "Cache-Control": "private, no-store", "X-Request-Id": requestId },
  });
}
