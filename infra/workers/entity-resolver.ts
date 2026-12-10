import type { Env } from "./index";

export type VertexGeminiCaller = (
  env: Env,
  sys: string,
  user: string,
  mime?: string,
  schema?: Record<string, unknown>,
  thinkingLevel?: "LOW" | "MEDIUM" | "HIGH",
  attribution?: { action?: string; trigger?: "user_request_entity_resolve" }
) => Promise<string>;

export interface EntityResolvePayload {
  domain: string;
  display_name: string;
  is_personal_site: boolean;
  feed_url: string | null;
  avatar_url: string | null;
  cached: boolean;
}

interface EntityResolveRequestBody {
  domain?: string;
  url?: string;
  sample_title?: string;
}

interface ExtractedHtmlHints {
  title: string | null;
  metaAuthor: string | null;
  ogSiteName: string | null;
  ogImage: string | null;
  appleTouchIcon: string | null;
  feedUrl: string | null;
  jsonLdAuthorName: string | null;
  jsonLdAuthorImage: string | null;
  jsonLdIsPerson: boolean;
}

interface GeminiEntityResponse {
  display_name?: string;
  is_personal_site?: boolean;
  feed_url?: string;
  avatar_url?: string;
}

interface CloudflareCacheStorage extends CacheStorage {
  readonly default?: Cache;
}

const DOMAIN_REGEX = /^[a-z0-9.-]+\.[a-z]{2,}$/;
const CACHE_TTL_SECONDS = 604800; // 7 days
const FETCH_TIMEOUT_MS = 5000;
const MAX_HTML_CHARS = 200_000;

const ENTITY_RESOLVE_SCHEMA: Record<string, unknown> = {
  type: "OBJECT",
  properties: {
    display_name: { type: "STRING" },
    is_personal_site: { type: "BOOLEAN" },
    feed_url: { type: "STRING" },
    avatar_url: { type: "STRING" },
  },
  required: ["display_name", "is_personal_site"],
};

function getEdgeCache(): Cache | null {
  const storage: CloudflareCacheStorage | undefined =
    typeof caches !== "undefined" ? caches : undefined;
  return storage?.default ?? null;
}

function normalizeDomain(input?: string, urlInput?: string): string | null {
  let candidate = (input ?? "").trim().toLowerCase();

  if (!candidate && urlInput) {
    const rawUrl = urlInput.trim();
    try {
      const parsed = new URL(
        rawUrl.startsWith("http://") || rawUrl.startsWith("https://")
          ? rawUrl
          : `https://${rawUrl}`
      );
      candidate = parsed.hostname.toLowerCase();
    } catch {
      return null;
    }
  } else if (candidate.includes("://") || candidate.includes("/")) {
    try {
      const parsed = new URL(
        candidate.startsWith("http://") || candidate.startsWith("https://")
          ? candidate
          : `https://${candidate}`
      );
      candidate = parsed.hostname.toLowerCase();
    } catch {
      return null;
    }
  }

  candidate = candidate.replace(/^www\./, "").replace(/\.$/, "");
  if (
    !candidate ||
    candidate.length > 253 ||
    candidate.includes("..") ||
    candidate.startsWith(".") ||
    candidate.startsWith("-") ||
    !DOMAIN_REGEX.test(candidate)
  ) {
    return null;
  }

  return candidate;
}

function decodeHtmlEntities(raw: string): string {
  return raw
    .replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&nbsp;/gi, " ")
    .replace(/&#x([0-9a-f]+);/gi, (_, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&#(\d+);/g, (_, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/\s+/g, " ")
    .trim();
}

function parseTagAttributes(tag: string): Record<string, string> {
  const attrs: Record<string, string> = {};
  const attrRegex = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/g;
  let match: RegExpExecArray | null = attrRegex.exec(tag);
  while (match !== null) {
    const key = match[1].toLowerCase();
    const value = match[2] ?? match[3] ?? match[4] ?? "";
    attrs[key] = decodeHtmlEntities(value);
    match = attrRegex.exec(tag);
  }
  return attrs;
}

function resolveAbsoluteUrl(href: string | null | undefined, baseUrl: string): string | null {
  const trimmed = (href ?? "").trim();
  if (!trimmed || trimmed.startsWith("data:") || trimmed.startsWith("javascript:")) {
    return null;
  }
  try {
    const resolved = new URL(trimmed, baseUrl);
    if (resolved.protocol !== "http:" && resolved.protocol !== "https:") {
      return null;
    }
    return resolved.toString();
  } catch {
    return null;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function extractImageUrlFromJsonLd(imageField: unknown, baseUrl: string): string | null {
  if (typeof imageField === "string") {
    return resolveAbsoluteUrl(imageField, baseUrl);
  }
  if (Array.isArray(imageField)) {
    for (const entry of imageField) {
      const found = extractImageUrlFromJsonLd(entry, baseUrl);
      if (found) return found;
    }
    return null;
  }
  if (isRecord(imageField)) {
    const urlValue = imageField.url ?? imageField.contentUrl;
    if (typeof urlValue === "string") {
      return resolveAbsoluteUrl(urlValue, baseUrl);
    }
  }
  return null;
}

function extractAuthorFromJsonLdNode(
  node: unknown,
  baseUrl: string
): { name: string | null; image: string | null; isPerson: boolean } {
  let name: string | null = null;
  let image: string | null = null;
  let isPerson = false;

  const visit = (current: unknown): void => {
    if (!current) return;
    if (Array.isArray(current)) {
      for (const item of current) {
        visit(item);
      }
      return;
    }
    if (!isRecord(current)) return;

    const typeField = current["@type"];
    const types = Array.isArray(typeField)
      ? typeField.filter((t): t is string => typeof t === "string")
      : typeof typeField === "string"
        ? [typeField]
        : [];

    if (types.includes("Person")) {
      isPerson = true;
      if (!name && typeof current.name === "string" && current.name.trim()) {
        name = current.name.trim();
      }
      if (!image) {
        image = extractImageUrlFromJsonLd(current.image, baseUrl);
      }
    }

    if ("author" in current && current.author) {
      const authorVal = current.author;
      if (typeof authorVal === "string" && authorVal.trim() && !name) {
        name = authorVal.trim();
      } else if (Array.isArray(authorVal)) {
        for (const a of authorVal) {
          if (typeof a === "string" && a.trim() && !name) {
            name = a.trim();
          } else if (isRecord(a)) {
            if (!name && typeof a.name === "string" && a.name.trim()) {
              name = a.name.trim();
            }
            if (!image) {
              image = extractImageUrlFromJsonLd(a.image, baseUrl);
            }
            if (a["@type"] === "Person") {
              isPerson = true;
            }
          }
        }
      } else if (isRecord(authorVal)) {
        if (!name && typeof authorVal.name === "string" && authorVal.name.trim()) {
          name = authorVal.name.trim();
        }
        if (!image) {
          image = extractImageUrlFromJsonLd(authorVal.image, baseUrl);
        }
        if (authorVal["@type"] === "Person") {
          isPerson = true;
        }
      }
    }

    if ("@graph" in current) {
      visit(current["@graph"]);
    }
  };

  visit(node);
  return { name, image, isPerson };
}

function extractHtmlHints(html: string, baseUrl: string): ExtractedHtmlHints {
  const snippet = html.slice(0, MAX_HTML_CHARS);

  let title: string | null = null;
  const titleMatch = snippet.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  if (titleMatch && titleMatch[1]) {
    const cleaned = decodeHtmlEntities(titleMatch[1]);
    if (cleaned) title = cleaned;
  }

  let metaAuthor: string | null = null;
  let ogSiteName: string | null = null;
  let ogImage: string | null = null;
  const metaRegex = /<meta\b[^>]*>/gi;
  let metaMatch: RegExpExecArray | null = metaRegex.exec(snippet);
  while (metaMatch !== null) {
    const attrs = parseTagAttributes(metaMatch[0]);
    const nameAttr = (attrs.name ?? "").toLowerCase();
    const propAttr = (attrs.property ?? "").toLowerCase();
    const content = (attrs.content ?? "").trim();

    if (content) {
      if (!metaAuthor && nameAttr === "author") {
        metaAuthor = content;
      }
      if (!ogSiteName && (propAttr === "og:site_name" || nameAttr === "og:site_name")) {
        ogSiteName = content;
      }
      if (!ogImage && (propAttr === "og:image" || nameAttr === "og:image")) {
        ogImage = resolveAbsoluteUrl(content, baseUrl);
      }
    }
    metaMatch = metaRegex.exec(snippet);
  }

  let feedUrl: string | null = null;
  let appleTouchIcon: string | null = null;
  const linkRegex = /<link\b[^>]*>/gi;
  let linkMatch: RegExpExecArray | null = linkRegex.exec(snippet);
  while (linkMatch !== null) {
    const attrs = parseTagAttributes(linkMatch[0]);
    const rel = (attrs.rel ?? "").toLowerCase();
    const type = (attrs.type ?? "").toLowerCase();
    const href = attrs.href;

    if (
      !feedUrl &&
      rel.split(/\s+/).includes("alternate") &&
      /^application\/(rss|atom)\+xml\b/i.test(type) &&
      href
    ) {
      feedUrl = resolveAbsoluteUrl(href, baseUrl);
    }

    if (!appleTouchIcon && rel.includes("apple-touch-icon") && href) {
      appleTouchIcon = resolveAbsoluteUrl(href, baseUrl);
    }

    linkMatch = linkRegex.exec(snippet);
  }

  let jsonLdAuthorName: string | null = null;
  let jsonLdAuthorImage: string | null = null;
  let jsonLdIsPerson = false;
  const ldRegex = /<script\b[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi;
  let ldMatch: RegExpExecArray | null = ldRegex.exec(snippet);
  while (ldMatch !== null) {
    const rawJson = (ldMatch[1] ?? "").trim();
    if (rawJson) {
      try {
        const parsed: unknown = JSON.parse(rawJson);
        const extracted = extractAuthorFromJsonLdNode(parsed, baseUrl);
        if (!jsonLdAuthorName && extracted.name) {
          jsonLdAuthorName = extracted.name;
        }
        if (!jsonLdAuthorImage && extracted.image) {
          jsonLdAuthorImage = extracted.image;
        }
        if (extracted.isPerson) {
          jsonLdIsPerson = true;
        }
      } catch {
        // Ignore malformed JSON-LD blocks on third-party sites
      }
    }
    ldMatch = ldRegex.exec(snippet);
  }

  return {
    title,
    metaAuthor,
    ogSiteName,
    ogImage,
    appleTouchIcon,
    feedUrl,
    jsonLdAuthorName,
    jsonLdAuthorImage,
    jsonLdIsPerson,
  };
}

function looksLikeRawDomainOrGeneric(name: string | null, domain: string): boolean {
  if (!name) return true;
  const trimmed = name.trim();
  if (!trimmed || trimmed.length < 2 || trimmed.length > 60) return true;

  const lower = trimmed.toLowerCase();
  const stem = domain.split(".")[0] ?? domain;
  if (lower === domain || lower === `www.${domain}` || lower === stem) {
    return true;
  }
  if (DOMAIN_REGEX.test(lower)) {
    return true;
  }
  const genericNames = new Set([
    "home",
    "homepage",
    "index",
    "blog",
    "essays",
    "articles",
    "welcome",
    "untitled",
    "wordpress",
    "substack",
    "medium",
  ]);
  if (genericNames.has(lower)) {
    return true;
  }
  return false;
}

function formatFallbackDomainName(domain: string): string {
  const stem = domain.split(".")[0] ?? domain;
  return stem
    .split(/[-_]/)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

function parseCachedPayload(raw: unknown): EntityResolvePayload | null {
  if (!isRecord(raw)) return null;
  if (
    typeof raw.domain !== "string" ||
    typeof raw.display_name !== "string" ||
    typeof raw.is_personal_site !== "boolean"
  ) {
    return null;
  }
  return {
    domain: raw.domain,
    display_name: raw.display_name,
    is_personal_site: raw.is_personal_site,
    feed_url: typeof raw.feed_url === "string" ? raw.feed_url : null,
    avatar_url: typeof raw.avatar_url === "string" ? raw.avatar_url : null,
    cached: true,
  };
}

export async function handleEntityResolve(
  request: Request,
  env: Env,
  callVertexGemini: VertexGeminiCaller
): Promise<Response> {
  let body: EntityResolveRequestBody;
  try {
    body = (await request.json()) as EntityResolveRequestBody;
  } catch {
    return Response.json(
      { code: "INVALID_JSON", message: "Request body must be valid JSON" },
      { status: 400 }
    );
  }

  const domain = normalizeDomain(body.domain, body.url);
  if (!domain) {
    return Response.json(
      { code: "INVALID_DOMAIN", message: "A valid domain or url is required" },
      { status: 400 }
    );
  }

  const sampleTitle = (body.sample_title ?? "").trim().slice(0, 240);
  const edgeCache = getEdgeCache();
  const cacheKey = new Request(`https://entity-cache.getreaderpod.app/v1/entities/${domain}`, {
    method: "GET",
  });

  if (edgeCache) {
    try {
      const cachedResp = await edgeCache.match(cacheKey);
      if (cachedResp) {
        const parsedCached: unknown = await cachedResp.json();
        const cachedPayload = parseCachedPayload(parsedCached);
        if (cachedPayload) {
          return Response.json(cachedPayload, {
            status: 200,
            headers: {
              "Cache-Control": `public, max-age=${CACHE_TTL_SECONDS}`,
            },
          });
        }
      }
    } catch {
      // Cache read failure falls through to live resolution
    }
  }

  const baseUrl = `https://${domain}/`;
  let hints: ExtractedHtmlHints = {
    title: null,
    metaAuthor: null,
    ogSiteName: null,
    ogImage: null,
    appleTouchIcon: null,
    feedUrl: null,
    jsonLdAuthorName: null,
    jsonLdAuthorImage: null,
    jsonLdIsPerson: false,
  };

  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
  try {
    const resp = await fetch(baseUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)",
        Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
      },
    });
    if (resp.ok) {
      const html = await resp.text();
      hints = extractHtmlHints(html, resp.url || baseUrl);
    }
  } catch {
    // Homepage fetch failed or timed out; proceed with Gemini/domain fallback
  } finally {
    clearTimeout(timeoutId);
  }

  let displayName: string | null =
    hints.jsonLdAuthorName ??
    hints.metaAuthor ??
    hints.ogSiteName ??
    hints.title;
  let isPersonalSite = hints.jsonLdIsPerson || Boolean(hints.jsonLdAuthorName || hints.metaAuthor);
  let feedUrl: string | null = hints.feedUrl;
  let avatarUrl: string | null =
    hints.jsonLdAuthorImage ?? hints.appleTouchIcon ?? hints.ogImage;

  if (looksLikeRawDomainOrGeneric(displayName, domain)) {
    const sysInstruction =
      "You are an editorial entity resolver for a reading app. Given a website domain and homepage metadata hints, " +
      "identify the canonical human-readable author or publication display_name (e.g. 'Paul Graham' for paulgraham.com, " +
      "'Stratechery' for stratechery.com, 'The Atlantic' for theatlantic.com), whether it is a personal site/blog " +
      "(is_personal_site), and optionally a known RSS/Atom feed_url or avatar_url if clearly indicated. " +
      "Never return a raw domain as display_name when a real author or publication name is known.";

    const userPrompt = JSON.stringify({
      domain,
      homepage_title: hints.title,
      meta_author: hints.metaAuthor,
      og_site_name: hints.ogSiteName,
      json_ld_author: hints.jsonLdAuthorName,
      discovered_feed_url: hints.feedUrl,
      discovered_avatar_url: avatarUrl,
      sample_title: sampleTitle || null,
    });

    try {
      const rawGemini = await callVertexGemini(
        env,
        sysInstruction,
        userPrompt,
        "application/json",
        ENTITY_RESOLVE_SCHEMA,
        "LOW",
        { action: "entity:resolve_domain", trigger: "user_request_entity_resolve" }
      );
      const parsed = JSON.parse(rawGemini) as GeminiEntityResponse;
      if (parsed.display_name && parsed.display_name.trim()) {
        displayName = parsed.display_name.trim();
      }
      if (typeof parsed.is_personal_site === "boolean") {
        isPersonalSite = parsed.is_personal_site;
      }
      if (!feedUrl && parsed.feed_url) {
        feedUrl = resolveAbsoluteUrl(parsed.feed_url, baseUrl);
      }
      if (!avatarUrl && parsed.avatar_url) {
        avatarUrl = resolveAbsoluteUrl(parsed.avatar_url, baseUrl);
      }
    } catch {
      // Fallback cleanly when Vertex AI is unavailable
    }
  }

  const finalDisplayName =
    displayName && displayName.trim()
      ? displayName.trim()
      : formatFallbackDomainName(domain);

  const payload: EntityResolvePayload = {
    domain,
    display_name: finalDisplayName,
    is_personal_site: isPersonalSite,
    feed_url: feedUrl,
    avatar_url: avatarUrl,
    cached: false,
  };

  const response = Response.json(payload, {
    status: 200,
    headers: {
      "Cache-Control": `public, max-age=${CACHE_TTL_SECONDS}`,
    },
  });

  if (edgeCache) {
    try {
      await edgeCache.put(cacheKey, response.clone());
    } catch {
      // Non-fatal if cache put fails
    }
  }

  return response;
}
