/**
 * ReaderPod RSSHub Radar Keyword Matcher
 *
 * Pure, deterministic matcher over cached RSSHub `/api/radar/rules` maps.
 * Emits strictly static, parameterless `rsshub://` routes as `FeedResolveCandidateDTO`
 * entries without any hardcoded publisher lists or network I/O (AGENTS.md D9).
 */

import type { RssHubRadarRule, RssHubRadarRulesMap } from "./author-rsshub";
import {
  canonicalFeedKey,
  normalizeDomain,
  type FeedResolveCandidateDTO,
} from "./directory-sync";
import { isSafePublicHttpUrl } from "./feed-parser";
import {
  normalizeRssHubRoutePathToUrl,
  parseSafeRssHubUrl,
  resolveRssHubUpstreamOrigin,
  type ParsedRssHubRoute,
} from "./rsshub-route";

export interface SearchRadarRulesOptions {
  limit?: number;
}

const DEFAULT_RADAR_SEARCH_LIMIT = 10;
const MIN_RADAR_SEARCH_LIMIT = 1;
const MAX_RADAR_SEARCH_LIMIT = 30;
const MIN_QUERY_LENGTH = 2;

const FORBIDDEN_STATIC_TARGET_RE = /[:*?#{}\s()]/;
const UNSAFE_DOMAIN_CHARS_RE = /[/?#@:\s\\]/;
const NON_ASCII_RE = /[^\x20-\x7e]/;

const INDEX_ROUTE_SEGMENTS: ReadonlySet<string> = new Set([
  "index",
  "home",
  "latest",
]);

interface ScoredRadarCandidate {
  candidate: FeedResolveCandidateDTO;
  score: number;
  routePathLength: number;
  canonicalUrl: string;
}

function clampLimit(rawLimit: number | undefined): number {
  if (typeof rawLimit !== "number" || !Number.isFinite(rawLimit)) {
    return DEFAULT_RADAR_SEARCH_LIMIT;
  }
  return Math.max(
    MIN_RADAR_SEARCH_LIMIT,
    Math.min(MAX_RADAR_SEARCH_LIMIT, Math.floor(rawLimit))
  );
}

function fnv1aHex(input: string): string {
  let hash = 2166136261;
  for (let i = 0; i < input.length; i += 1) {
    hash ^= input.charCodeAt(i);
    hash = Math.imul(hash, 16777619);
  }
  return (hash >>> 0).toString(16).padStart(8, "0");
}

function buildRouteSlug(namespace: string, routePath: string): string {
  const prefix = `/${namespace}/`;
  const relative = routePath.toLowerCase().startsWith(prefix.toLowerCase())
    ? routePath.slice(prefix.length)
    : routePath;
  const asciiSlug = relative
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  const needsHashSuffix =
    !asciiSlug || asciiSlug.length > 64 || NON_ASCII_RE.test(relative);
  if (!needsHashSuffix) {
    return asciiSlug;
  }
  const suffix = fnv1aHex(routePath.toLowerCase());
  const trimmedPrefix = asciiSlug.slice(0, 55).replace(/-+$/, "");
  return trimmedPrefix ? `${trimmedPrefix}-${suffix}` : suffix;
}

function buildSafeDomainSiteUrl(domain: string): string {
  if (!domain || !domain.includes(".") || UNSAFE_DOMAIN_CHARS_RE.test(domain)) {
    return "";
  }
  const candidate = `https://${domain}`;
  if (!isSafePublicHttpUrl(candidate)) {
    return "";
  }
  try {
    const parsed = new URL(candidate);
    if (
      parsed.pathname !== "/" ||
      parsed.search !== "" ||
      parsed.hash !== "" ||
      parsed.username !== "" ||
      parsed.password !== "" ||
      parsed.port !== ""
    ) {
      return "";
    }
    return candidate;
  } catch {
    return "";
  }
}

function parseStaticRssHubTarget(target: unknown): ParsedRssHubRoute | null {
  if (typeof target !== "string") return null;
  const trimmed = target.trim();
  if (!trimmed.startsWith("/") || trimmed.includes("//")) return null;
  if (FORBIDDEN_STATIC_TARGET_RE.test(trimmed)) return null;
  const canonicalUrl = normalizeRssHubRoutePathToUrl(trimmed);
  if (!canonicalUrl) return null;
  return parseSafeRssHubUrl(canonicalUrl);
}

/**
 * Validates that a Radar rule `target` is a strictly static, parameterless RSSHub route path
 * (no `:param`, `*`, `?`, `#`, whitespace, braces, or parens) that normalizes into a safe
 * `rsshub://<namespace>/<path>` URI.
 */
export function isStaticRssHubTarget(target: string): boolean {
  return parseStaticRssHubTarget(target) !== null;
}

function hasRootSourcePattern(source: unknown): boolean {
  if (!Array.isArray(source)) return false;
  for (const pattern of source) {
    if (typeof pattern === "string" && pattern.trim() === "/") {
      return true;
    }
  }
  return false;
}

interface RuleMatchFields {
  rawSiteNameLower: string;
  domainLower: string;
  domainStem: string;
  hostLower: string;
  ruleTitleLower: string;
  namespaceLower: string;
  routePathLower: string;
  routeSegments: string[];
  subdomainRank: 0 | 1 | 2;
  hasRootSource: boolean;
}

function allTokensMatch(
  tokens: readonly string[],
  fields: {
    siteNameLower: string;
    hostLower: string;
    ruleTitleLower: string;
    routePathLower: string;
  }
): boolean {
  for (const token of tokens) {
    if (
      !fields.siteNameLower.includes(token) &&
      !fields.hostLower.includes(token) &&
      !fields.ruleTitleLower.includes(token) &&
      !fields.routePathLower.includes(token)
    ) {
      return false;
    }
  }
  return true;
}

function scoreSingleToken(
  token: string,
  fields: RuleMatchFields
): { score: number; matchedSite: boolean; matchedRoute: boolean } {
  let siteScore = 0;
  if (fields.rawSiteNameLower && fields.rawSiteNameLower === token) {
    siteScore = 5000;
  } else if (
    fields.domainLower === token ||
    fields.hostLower === token ||
    fields.domainStem === token ||
    fields.namespaceLower === token
  ) {
    siteScore = 4800;
  } else if (fields.rawSiteNameLower && fields.rawSiteNameLower.startsWith(token)) {
    siteScore = 3800;
  } else if (
    fields.domainLower.startsWith(token) ||
    fields.domainStem.startsWith(token) ||
    fields.namespaceLower.startsWith(token)
  ) {
    siteScore = 3600;
  } else if (fields.rawSiteNameLower && fields.rawSiteNameLower.includes(token)) {
    siteScore = 2800;
  } else if (
    fields.domainLower.includes(token) ||
    fields.hostLower.includes(token) ||
    fields.namespaceLower.includes(token)
  ) {
    siteScore = 2600;
  }

  let routeScore = 0;
  if (fields.ruleTitleLower && fields.ruleTitleLower === token) {
    routeScore = 2200;
  } else if (fields.routeSegments.includes(token)) {
    routeScore = 2000;
  } else if (fields.ruleTitleLower && fields.ruleTitleLower.startsWith(token)) {
    routeScore = 1800;
  } else if (fields.ruleTitleLower && fields.ruleTitleLower.includes(token)) {
    routeScore = 1500;
  } else if (fields.routePathLower.includes(token)) {
    routeScore = 1200;
  }

  return {
    score: Math.max(siteScore, routeScore),
    matchedSite: siteScore > 0,
    matchedRoute: routeScore > 0,
  };
}

function scoreMatch(
  normalizedQuery: string,
  tokens: readonly string[],
  fields: RuleMatchFields
): number {
  let baseScore = 0;

  // Primary relevance tiers (multiples of 500/1000 so route bonus 0..99 never inverts tiers)
  if (fields.rawSiteNameLower && fields.rawSiteNameLower === normalizedQuery) {
    baseScore = 10000;
  } else if (
    fields.domainLower === normalizedQuery ||
    fields.hostLower === normalizedQuery
  ) {
    baseScore = 9500;
  } else if (
    fields.domainStem === normalizedQuery ||
    fields.namespaceLower === normalizedQuery
  ) {
    baseScore = 9000;
  } else if (
    fields.rawSiteNameLower &&
    fields.rawSiteNameLower.startsWith(normalizedQuery)
  ) {
    baseScore = 7500;
  } else if (
    fields.domainLower.startsWith(normalizedQuery) ||
    fields.domainStem.startsWith(normalizedQuery) ||
    fields.namespaceLower.startsWith(normalizedQuery)
  ) {
    baseScore = 7000;
  } else if (
    fields.rawSiteNameLower &&
    fields.rawSiteNameLower.includes(normalizedQuery)
  ) {
    baseScore = 5500;
  } else if (
    fields.domainLower.includes(normalizedQuery) ||
    fields.hostLower.includes(normalizedQuery) ||
    fields.namespaceLower.includes(normalizedQuery)
  ) {
    baseScore = 5000;
  } else if (
    fields.ruleTitleLower &&
    fields.ruleTitleLower === normalizedQuery
  ) {
    baseScore = 4000;
  } else if (
    fields.ruleTitleLower &&
    fields.ruleTitleLower.startsWith(normalizedQuery)
  ) {
    baseScore = 3500;
  } else if (
    fields.ruleTitleLower &&
    fields.ruleTitleLower.includes(normalizedQuery)
  ) {
    baseScore = 3000;
  } else if (fields.routeSegments.includes(normalizedQuery)) {
    baseScore = 2500;
  } else if (fields.routePathLower.includes(normalizedQuery)) {
    baseScore = 2000;
  } else if (tokens.length > 1) {
    let sum = 0;
    let anySiteMatch = false;
    let anyRouteMatch = false;
    for (const token of tokens) {
      const tokenResult = scoreSingleToken(token, fields);
      sum += tokenResult.score;
      if (tokenResult.matchedSite) anySiteMatch = true;
      if (tokenResult.matchedRoute) anyRouteMatch = true;
    }
    const crossFieldBonus = anySiteMatch && anyRouteMatch ? 1000 : 0;
    baseScore = Math.min(8500, Math.round(sum / tokens.length) + crossFieldBonus);
  }

  // Secondary route generality / index preference bonus (strictly bounded to 0..99)
  let routeBonus = 0;
  if (fields.hasRootSource) {
    routeBonus += fields.subdomainRank > 0 ? 40 : 10;
  }
  const secondSegment = fields.routeSegments[1] ?? "";
  if (fields.routeSegments.length === 2 && INDEX_ROUTE_SEGMENTS.has(secondSegment)) {
    routeBonus += 25;
  }
  if (fields.subdomainRank === 2) {
    routeBonus += 15;
  } else if (fields.subdomainRank === 1) {
    routeBonus += 12;
  }
  const extraSegments = Math.max(0, fields.routeSegments.length - 2);
  routeBonus += Math.max(0, 19 - extraSegments * 5);

  return baseScore + routeBonus;
}

function compareScoredCandidates(
  a: ScoredRadarCandidate,
  b: ScoredRadarCandidate
): number {
  if (a.score !== b.score) return b.score - a.score;
  if (a.routePathLength !== b.routePathLength) {
    return a.routePathLength - b.routePathLength;
  }
  const urlCmp = a.canonicalUrl.localeCompare(b.canonicalUrl);
  if (urlCmp !== 0) return urlCmp;
  if (a.candidate.title.length !== b.candidate.title.length) {
    return a.candidate.title.length - b.candidate.title.length;
  }
  return a.candidate.title.localeCompare(b.candidate.title);
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/**
 * Searches an RSSHub Radar rules map for static, parameterless routes matching `rawQuery`
 * (supports CJK, Latin, domain, and multi-word queries) with deterministic ranking and
 * canonical feed-URL deduplication.
 */
export function searchRssHubRadarRules(
  rules: RssHubRadarRulesMap | null | undefined,
  rawQuery: string,
  options?: SearchRadarRulesOptions
): FeedResolveCandidateDTO[] {
  if (!isPlainRecord(rules) || typeof rawQuery !== "string") {
    return [];
  }

  const normalizedQuery = rawQuery.trim().toLowerCase().replace(/\s+/g, " ");
  if (normalizedQuery.length < MIN_QUERY_LENGTH) {
    return [];
  }
  const tokens = normalizedQuery.split(" ").filter(Boolean);
  if (tokens.length === 0) {
    return [];
  }

  const limit = clampLimit(options?.limit);
  const bestByFeedKey = new Map<string, ScoredRadarCandidate>();

  for (const [rawDomainKey, domainEntry] of Object.entries(rules)) {
    if (rawDomainKey.startsWith("_") || !isPlainRecord(domainEntry)) {
      continue;
    }

    const domain = normalizeDomain(rawDomainKey);
    if (!domain) continue;

    const rawSiteName =
      typeof domainEntry._name === "string" ? domainEntry._name.trim() : "";
    const siteName = rawSiteName || domain;
    const rawSiteNameLower = rawSiteName.toLowerCase();
    const siteNameLower = siteName.toLowerCase();
    const domainStem = domain.split(".")[0] ?? "";

    for (const [subKey, subVal] of Object.entries(domainEntry)) {
      if (subKey.startsWith("_") || !Array.isArray(subVal)) {
        continue;
      }

      const subdomainRank: 0 | 1 | 2 =
        subKey === "." ? 2 : subKey.toLowerCase() === "www" ? 1 : 0;
      const subLower = subdomainRank > 0 ? "" : subKey.trim().toLowerCase();
      const hostLower = subLower ? `${subLower}.${domain}` : domain;

      for (const rawRule of subVal) {
        if (!isPlainRecord(rawRule)) continue;
        const rule: RssHubRadarRule = rawRule;

        if (typeof rule.target !== "string") continue;
        const trimmedTarget = rule.target.trim();
        if (
          !trimmedTarget.startsWith("/") ||
          trimmedTarget.includes("//") ||
          FORBIDDEN_STATIC_TARGET_RE.test(trimmedTarget)
        ) {
          continue;
        }

        const ruleTitle = typeof rule.title === "string" ? rule.title.trim() : "";
        const ruleTitleLower = ruleTitle.toLowerCase();

        // Fast pre-check before URL normalization/parsing
        if (
          !allTokensMatch(tokens, {
            siteNameLower,
            hostLower,
            ruleTitleLower,
            routePathLower: trimmedTarget.toLowerCase(),
          })
        ) {
          continue;
        }

        const parsedRoute = parseStaticRssHubTarget(trimmedTarget);
        if (!parsedRoute) continue;

        const routePathLower = parsedRoute.routePath.toLowerCase();
        const namespaceLower = parsedRoute.namespace.toLowerCase();

        // Exact token verification against canonical parsed route
        if (
          !allTokensMatch(tokens, {
            siteNameLower,
            hostLower,
            ruleTitleLower,
            routePathLower,
          })
        ) {
          continue;
        }

        const routeSegments = routePathLower.split("/").filter(Boolean);
        const score = scoreMatch(normalizedQuery, tokens, {
          rawSiteNameLower,
          domainLower: domain,
          domainStem,
          hostLower,
          ruleTitleLower,
          namespaceLower,
          routePathLower,
          routeSegments,
          subdomainRank,
          hasRootSource: hasRootSourcePattern(rule.source),
        });

        const feedKey = canonicalFeedKey(parsedRoute.canonicalUrl);
        if (!feedKey) continue;

        const origin = resolveRssHubUpstreamOrigin(parsedRoute.namespace, null);
        const safeOriginSiteUrl =
          origin.siteUrl && isSafePublicHttpUrl(origin.siteUrl)
            ? origin.siteUrl
            : "";
        const siteUrl = safeOriginSiteUrl || buildSafeDomainSiteUrl(domain);
        const siteDomain = origin.siteDomain || domain;

        const title =
          ruleTitle && ruleTitleLower !== siteNameLower
            ? `${siteName} · ${ruleTitle}`
            : siteName;
        const routeSlug = buildRouteSlug(
          parsedRoute.namespace,
          parsedRoute.routePath
        );

        const scored: ScoredRadarCandidate = {
          candidate: {
            id: `radar-kw-${parsedRoute.namespace}-${routeSlug}`,
            title,
            subtitle: parsedRoute.canonicalUrl,
            feed_url: parsedRoute.canonicalUrl,
            fallback_feed_url: null,
            site_url: siteUrl,
            site_domain: siteDomain,
            language: null,
            categories: [],
            source_kind: "feed",
            transport: "rsshub",
            discovered_via: "rsshub_radar",
          },
          score,
          routePathLength: parsedRoute.routePath.length,
          canonicalUrl: parsedRoute.canonicalUrl,
        };

        const existing = bestByFeedKey.get(feedKey);
        if (!existing || compareScoredCandidates(scored, existing) < 0) {
          bestByFeedKey.set(feedKey, scored);
        }
      }
    }
  }

  return Array.from(bestByFeedKey.values())
    .sort(compareScoredCandidates)
    .slice(0, limit)
    .map((entry) => entry.candidate);
}
