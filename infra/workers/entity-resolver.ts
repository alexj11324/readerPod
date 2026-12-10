import type { Env } from "./index";
import { generateEntityResolution } from "./ai/entity";
import { EdgeBudgetAdmissionError } from "./cost-budget-guard";
import { validateSafePublicHttpUrl } from "./url-safety";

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

interface CloudflareCacheStorage extends CacheStorage {
  readonly default?: Cache;
}

const DOMAIN_REGEX = /^[a-z0-9.-]+\.[a-z]{2,}$/;
const CACHE_TTL_SECONDS = 604800; // 7 days
const ENTITY_CACHE_VERSION = "v2";
const FETCH_TIMEOUT_MS = 5000;
const CANDIDATE_FETCH_TIMEOUT_MS = 4000;
const FEED_PROBE_BYTES = 8192;
const MAX_HTML_CHARS = 200_000;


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

function resolveAbsoluteUrl(href: string | null | undefined, baseUrl?: string): string | null {
  const trimmed = (href ?? "").trim();
  if (!trimmed || trimmed.startsWith("data:") || trimmed.startsWith("javascript:")) {
    return null;
  }
  const safe = validateSafePublicHttpUrl(trimmed, baseUrl);
  return safe.ok ? safe.url.toString() : null;
}

async function cancelResponseBody(response: Response): Promise<void> {
  if (!response.body) return;
  try {
    await response.body.cancel();
  } catch {
    // Ignore cancellation failures on already-consumed bodies
  }
}

async function fetchValidatedPublicUrl(
  rawUrl: string,
  accept: string,
  signal: AbortSignal
): Promise<{ response: Response; finalUrl: string } | null> {
  let currentUrl = rawUrl;
  for (let redirectCount = 0; redirectCount <= 3; redirectCount += 1) {
    const safe = validateSafePublicHttpUrl(currentUrl);
    if (!safe.ok) return null;
    let response: Response;
    try {
      response = await fetch(safe.url.toString(), {
        method: "GET",
        redirect: "manual",
        signal,
        headers: {
          "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)",
          Accept: accept,
        },
      });
    } catch {
      return null;
    }

    if (![301, 302, 303, 307, 308].includes(response.status)) {
      return { response, finalUrl: safe.url.toString() };
    }
    const location = (response.headers.get("location") || "").trim();
    await cancelResponseBody(response);
    if (!location) return null;
    try {
      currentUrl = new URL(location, safe.url).toString();
    } catch {
      return null;
    }
  }
  return null;
}

async function readResponsePrefix(response: Response, maxBytes: number): Promise<string> {
  if (!response.body) return "";
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let text = "";
  let received = 0;
  try {
    while (received < maxBytes) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      const remaining = maxBytes - received;
      const chunk = value.byteLength > remaining ? value.slice(0, remaining) : value;
      received += chunk.byteLength;
      text += decoder.decode(chunk, { stream: true });
      if (value.byteLength > remaining) break;
    }
    text += decoder.decode();
  } catch {
    // Treat probe read failures as unverifiable rather than poisoning resolution
  } finally {
    try {
      await reader.cancel();
    } catch {
      // Ignore cancellation failures on completed probes
    }
  }
  return text;
}

function findXmlDoctypeEnd(text: string, startIndex: number): number {
  let quote: string | null = null;
  let subsetDepth = 0;
  let index = startIndex + "<!doctype".length;
  while (index < text.length) {
    if (quote) {
      if (text[index] === quote) quote = null;
      index += 1;
      continue;
    }
    if (text.startsWith("<!--", index)) {
      const end = text.indexOf("-->", index + 4);
      if (end < 0) return -1;
      index = end + 3;
      continue;
    }
    if (text.startsWith("<?", index)) {
      const end = text.indexOf("?>", index + 2);
      if (end < 0) return -1;
      index = end + 2;
      continue;
    }
    const char = text[index];
    if (char === '"' || char === "'") {
      quote = char;
    } else if (char === "[") {
      subsetDepth += 1;
    } else if (char === "]" && subsetDepth > 0) {
      subsetDepth -= 1;
    } else if (char === ">" && subsetDepth === 0) {
      return index + 1;
    }
    index += 1;
  }
  return -1;
}

function xmlRootTagName(prefix: string): string | null {
  const text = prefix.slice(0, 4096);
  let index = text.charCodeAt(0) === 0xfeff ? 1 : 0;
  for (let prologParts = 0; prologParts < 24; prologParts += 1) {
    while (/\s/.test(text[index] ?? "")) index += 1;
    if (text.startsWith("<?", index)) {
      const end = text.indexOf("?>", index + 2);
      if (end < 0) return null;
      index = end + 2;
      continue;
    }
    if (text.startsWith("<!--", index)) {
      const end = text.indexOf("-->", index + 4);
      if (end < 0) return null;
      index = end + 3;
      continue;
    }
    if (text.slice(index, index + "<!doctype".length).toLowerCase() === "<!doctype") {
      const end = findXmlDoctypeEnd(text, index);
      if (end < 0) return null;
      index = end;
      continue;
    }
    break;
  }
  while (/\s/.test(text[index] ?? "")) index += 1;
  const rootMatch = /^<([A-Za-z_][A-Za-z0-9:._-]*)(?=[\s/>])/.exec(text.slice(index, index + 512));
  return rootMatch?.[1] ?? null;
}

function looksLikeFeedDocument(prefix: string): boolean {
  const root = xmlRootTagName(prefix);
  return root === "rss" || root === "feed" || root === "rdf:RDF";
}

async function verifyFeedUrlCandidate(rawUrl: string, baseUrl: string): Promise<string | null> {
  const resolved = resolveAbsoluteUrl(rawUrl, baseUrl);
  if (!resolved) return null;
  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), CANDIDATE_FETCH_TIMEOUT_MS);
  try {
    const result = await fetchValidatedPublicUrl(
      resolved,
      "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.8",
      controller.signal
    );
    if (!result) return null;
    if (!result.response.ok) {
      await cancelResponseBody(result.response);
      return null;
    }
    const prefix = await readResponsePrefix(result.response, FEED_PROBE_BYTES);
    if (!looksLikeFeedDocument(prefix)) return null;
    return resolved;
  } catch {
    return null;
  } finally {
    clearTimeout(timeoutId);
    controller.abort();
  }
}

async function verifyAvatarUrlCandidate(rawUrl: string, baseUrl: string): Promise<string | null> {
  const resolved = resolveAbsoluteUrl(rawUrl, baseUrl);
  if (!resolved) return null;
  const controller = new AbortController();
  const timeoutId = setTimeout(() => controller.abort(), CANDIDATE_FETCH_TIMEOUT_MS);
  try {
    const result = await fetchValidatedPublicUrl(
      resolved,
      "image/avif,image/webp,image/png,image/jpeg,image/*",
      controller.signal
    );
    if (!result) return null;
    if (!result.response.ok) {
      await cancelResponseBody(result.response);
      return null;
    }
    const contentType = (result.response.headers.get("content-type") || "").toLowerCase();
    await cancelResponseBody(result.response);
    return contentType.startsWith("image/") ? resolved : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timeoutId);
    controller.abort();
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
    feed_url: typeof raw.feed_url === "string" ? resolveAbsoluteUrl(raw.feed_url) : null,
    avatar_url: typeof raw.avatar_url === "string" ? resolveAbsoluteUrl(raw.avatar_url) : null,
    cached: true,
  };
}

export async function handleEntityResolve(
  request: Request,
  env: Env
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
  const cacheKey = new Request(`https://entity-cache.getreaderpod.app/${ENTITY_CACHE_VERSION}/entities/${domain}`, {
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
    const result = await fetchValidatedPublicUrl(
      baseUrl,
      "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
      controller.signal
    );
    if (result) {
      if (result.response.ok) {
        const html = await readResponsePrefix(result.response, MAX_HTML_CHARS);
        hints = extractHtmlHints(html, result.finalUrl || baseUrl);
      } else {
        await cancelResponseBody(result.response);
      }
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
      "Never invent, guess, or construct URLs; omit optional URL fields unless they are clearly supported. " +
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
      const parsed = await generateEntityResolution({
        env,
        instructions: sysInstruction,
        userPrompt,
      });
      if (parsed.display_name && parsed.display_name.trim()) {
        displayName = parsed.display_name.trim();
      }
      if (typeof parsed.is_personal_site === "boolean") {
        isPersonalSite = parsed.is_personal_site;
      }
      const candidateFeedUrl = !feedUrl && parsed.feed_url ? parsed.feed_url : null;
      const candidateAvatarUrl = !avatarUrl && parsed.avatar_url ? parsed.avatar_url : null;
      if (candidateFeedUrl || candidateAvatarUrl) {
        const [verifiedFeedUrl, verifiedAvatarUrl] = await Promise.all([
          candidateFeedUrl ? verifyFeedUrlCandidate(candidateFeedUrl, baseUrl) : Promise.resolve(null),
          candidateAvatarUrl ? verifyAvatarUrlCandidate(candidateAvatarUrl, baseUrl) : Promise.resolve(null),
        ]);
        if (verifiedFeedUrl) {
          feedUrl = verifiedFeedUrl;
        }
        if (verifiedAvatarUrl) {
          avatarUrl = verifiedAvatarUrl;
        }
      }
    } catch (err) {
      if (err instanceof EdgeBudgetAdmissionError) {
        return Response.json(
          { code: err.reason.toUpperCase(), message: err.message, sku_id: err.skuId },
          { status: err.httpStatus }
        );
      }
      // Fallback cleanly when the AI provider is unavailable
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
