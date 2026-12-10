import { parseHTML } from "linkedom/worker";
import { capturePostHogEvent, type PostHogEnv } from "./authors";
import { parseCanonicalFeed } from "./feed-parser";
import { scheduleR2Write, sha256Hex } from "./r2-cache";
import {
  firecrawlFetchJson,
  resolveFirecrawlTransport,
  type FirecrawlEnv,
} from "./author-firecrawl";
import { admitEdgeExtractionFallback, type CostGuardEnv } from "./cost-budget-guard";

export const URL_RESOLVER_MAX_HOPS = 6;
export const URL_RESOLVER_HOP_TIMEOUT_MS = 8_000;
export const URL_RESOLVER_TOTAL_TIMEOUT_MS = 12_000;
export const URL_RESOLVER_MAX_HTML_BYTES = 512 * 1024;
export const URL_RESOLVER_POSITIVE_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
export const URL_RESOLVER_NEGATIVE_CACHE_TTL_MS = 5 * 60 * 1000;

const RESOLVER_DESKTOP_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15";

const FIRECRAWL_RESOLVE_TIMEOUT_MS = 18_000;

export type UrlResolutionStatus =
  | "resolved"
  | "direct"
  | "unresolved"
  | "blocked"
  | "failed";

export type UrlResolutionProvider =
  | "cache"
  | "native_http"
  | "html_rewriter"
  | "domain_adapter_apple_news"
  | "domain_adapter_techmeme"
  | "firecrawl_fallback"
  | "none";

export interface UrlResolutionHop {
  url: string;
  status: number;
  kind: "http_redirect" | "meta_refresh" | "adapter_extract" | "firecrawl_metadata";
}

export interface WrapperMetadata {
  title?: string | null;
  publisher?: string | null;
  description?: string | null;
  imageUrl?: string | null;
}

export interface FirecrawlScrapePayload {
  html?: string;
  markdown?: string;
  metadata?: Record<string, unknown>;
}

export interface UrlResolutionResult {
  sourceUrl: string;
  resolvedUrl: string;
  changed: boolean;
  status: UrlResolutionStatus;
  provider: UrlResolutionProvider;
  adapterName: string | null;
  hops: UrlResolutionHop[];
  cacheHit: boolean;
  latencyMs: number;
  creditsUsed: number;
  fallbackReason: string | null;
  interstitialDetected: boolean;
  wrapperMeta?: WrapperMetadata;
  /** Reused by downstream extractor when the final URL returned HTTP 200 HTML or text/markdown. */
  prefetchedHtml?: string;
  /** Content-Type header associated with `prefetchedHtml` (preserves direct text/markdown single-fetch). */
  prefetchedContentType?: string;
  /** Reused by downstream extractor when Firecrawl fallback was needed, preventing double billing. */
  firecrawlScrapeData?: FirecrawlScrapePayload;
}

export interface UrlResolverEnv extends PostHogEnv, FirecrawlEnv, CostGuardEnv {
  CONTENT_BUCKET?: R2Bucket;
  FIRECRAWL_API_KEY?: string;
  ALLOW_PAID_EXTRACTION_FALLBACK?: string;
}

export interface ResolveUrlOptions {
  forceRefresh?: boolean;
  context?: "discover" | "reader" | "import";
  /** Optional custom fetch function for deterministic tests. */
  fetchFn?: typeof fetch;
  /** Lower HTML capture ceiling for metadata-only callers; defaults to the full resolver cap. */
  maxHtmlBytes?: number;
  /** Total resolution deadline including response-body streaming; defaults to 12s. */
  totalTimeoutMs?: number;
}

export interface AdapterMatch {
  targetUrl: string | null;
  interstitialDetected: boolean;
  wrapperMeta?: WrapperMetadata;
  reason?: string;
}

export interface UrlResolverAdapter {
  readonly name: string;
  readonly providerLabel: UrlResolutionProvider;
  matches(url: URL): boolean;
  /** Optional pre-fetch resolution (e.g. Techmeme RSS feed lookup). */
  resolveBeforeFetch?(url: URL, fetchFn: typeof fetch): Promise<AdapterMatch | null>;
  /** Deterministic extraction from HTTP 200 interstitial HTML (no script execution, no title guessing). */
  extractFromHtml?(html: string, url: URL): Promise<AdapterMatch | null>;
}

interface CachedUrlResolution {
  sourceUrl: string;
  resolvedUrl: string;
  changed: boolean;
  status: "resolved" | "direct" | "unresolved" | "failed";
  provider: UrlResolutionProvider;
  adapterName: string | null;
  hops: UrlResolutionHop[];
  fallbackReason: string | null;
  interstitialDetected: boolean;
  wrapperMeta?: WrapperMetadata;
  _cached_at: number;
}

const HTTP_REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

// ---------------------------------------------------------------------------
// Security & SSRF Guards (IPv4, IPv6, obfuscated literals, internal hosts)
// ---------------------------------------------------------------------------

function parseIpv4Octets(host: string): [number, number, number, number] | null {
  // Standard dotted quad
  const quad = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (quad) {
    const nums = [Number(quad[1]), Number(quad[2]), Number(quad[3]), Number(quad[4])];
    if (nums.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)) {
      return [nums[0], nums[1], nums[2], nums[3]];
    }
    return null;
  }

  // Single 32-bit decimal or hex integer (e.g. 2130706433 or 0x7f000001)
  if (/^\d+$/.test(host) || /^0x[0-9a-f]+$/i.test(host)) {
    const val = host.startsWith("0x") || host.startsWith("0X") ? Number.parseInt(host, 16) : Number(host);
    if (Number.isInteger(val) && val >= 0 && val <= 0xffffffff) {
      return [(val >>> 24) & 255, (val >>> 16) & 255, (val >>> 8) & 255, val & 255];
    }
  }

  // Octal/hex dotted quad (e.g. 0177.0.0.1)
  const parts = host.split(".");
  if (parts.length === 4 && parts.every((p) => /^(0x[0-9a-f]+|0[0-7]+|\d+)$/i.test(p))) {
    const nums = parts.map((p) => {
      if (/^0x/i.test(p)) return Number.parseInt(p, 16);
      if (p.length > 1 && p.startsWith("0")) return Number.parseInt(p, 8);
      return Number(p);
    });
    if (nums.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)) {
      return [nums[0], nums[1], nums[2], nums[3]];
    }
  }

  return null;
}

function isDisallowedIpv4(octets: [number, number, number, number]): boolean {
  const [a, b] = octets;
  if (a === 0) return true; // 0.0.0.0/8 (this network)
  if (a === 10) return true; // 10.0.0.0/8 (RFC1918)
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 (CGNAT)
  if (a === 127) return true; // 127.0.0.0/8 (loopback)
  if (a === 169 && b === 254) return true; // 169.254.0.0/16 (link-local / cloud metadata)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 (RFC1918)
  if (a === 192 && b === 168) return true; // 192.168.0.0/16 (RFC1918)
  if (a === 192 && b === 0) return true; // 192.0.0.0/24 & 192.0.2.0/24
  if (a === 198 && (b === 18 || b === 19)) return true; // 198.18.0.0/15 (benchmarking)
  if (a >= 224) return true; // multicast & reserved (224.0.0.0/4, 240.0.0.0/4)
  return false;
}

function isDisallowedIpv6(rawHost: string): boolean {
  const host = rawHost.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host.includes(":")) return false;
  if (host === "::" || host === "::1" || host === "0:0:0:0:0:0:0:1" || host === "0:0:0:0:0:0:0:0") {
    return true;
  }
  // Strip zone index if present (e.g. fe80::1%eth0)
  const noZone = host.split("%")[0];
  // IPv4-mapped IPv6 in dotted form (::ffff:127.0.0.1)
  const v4MappedDotted = noZone.match(/^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/i);
  if (v4MappedDotted) {
    const octets = parseIpv4Octets(v4MappedDotted[1]);
    return octets ? isDisallowedIpv4(octets) : true;
  }
  // IPv4-mapped IPv6 in hex form (::ffff:7f00:1 or ::ffff:a9fe:a9fe)
  const v4MappedHex = noZone.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/i);
  if (v4MappedHex) {
    const hi = Number.parseInt(v4MappedHex[1], 16);
    const lo = Number.parseInt(v4MappedHex[2], 16);
    const octets: [number, number, number, number] = [
      (hi >>> 8) & 255,
      hi & 255,
      (lo >>> 8) & 255,
      lo & 255,
    ];
    return isDisallowedIpv4(octets);
  }
  // ULA (fc00::/7), link-local (fe80::/10), multicast (ff00::/8)
  const firstGroup = noZone.split(":")[0];
  if (firstGroup) {
    const val = Number.parseInt(firstGroup, 16);
    if (!Number.isNaN(val)) {
      if ((val & 0xfe00) === 0xfc00) return true; // fc00::/7
      if ((val & 0xffc0) === 0xfe80) return true; // fe80::/10
      if ((val & 0xff00) === 0xff00) return true; // ff00::/8
    }
  }
  return false;
}

export function isPrivateOrBlockedHost(hostname: string): boolean {
  const host = hostname.trim().toLowerCase().replace(/^\[|\]$/g, "").replace(/\.+$/, "");
  if (!host) return true;
  if (
    host === "localhost" ||
    host === "localhost.localdomain" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    host === "metadata.google.internal" ||
    host === "metadata.goog" ||
    host === "metadata" ||
    host === "instance-data"
  ) {
    return true;
  }
  if (isDisallowedIpv6(host)) {
    return true;
  }
  const octets = parseIpv4Octets(host);
  if (octets && isDisallowedIpv4(octets)) {
    return true;
  }
  return false;
}

export function validateSafePublicHttpUrl(
  rawUrl: string,
  baseUrl?: string
): { ok: true; url: URL } | { ok: false; reason: string } {
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    return { ok: false, reason: "empty_url" };
  }
  let parsed: URL;
  try {
    parsed = baseUrl ? new URL(trimmed, baseUrl) : new URL(trimmed);
  } catch {
    return { ok: false, reason: "invalid_url" };
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return { ok: false, reason: `disallowed_scheme_${parsed.protocol.replace(/:$/, "")}` };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, reason: "embedded_credentials_disallowed" };
  }
  if (isPrivateOrBlockedHost(parsed.hostname)) {
    return { ok: false, reason: "private_or_blocked_host" };
  }
  return { ok: true, url: parsed };
}

export function normalizeUrlForResolverCache(rawUrl: string): string {
  try {
    const u = new URL(rawUrl.trim());
    u.hash = "";
    u.hostname = u.hostname.toLowerCase();
    return u.toString();
  } catch {
    return rawUrl.trim();
  }
}

// ---------------------------------------------------------------------------
// HTMLRewriter + Linkedom Deterministic HTML Extraction Helpers
// ---------------------------------------------------------------------------

function decodeBasicHtmlEntities(raw: string): string {
  return raw
    .replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&#8217;/g, "’")
    .replace(/&#8220;/g, "“")
    .replace(/&#8221;/g, "”")
    .trim();
}

function parseMetaRefreshTarget(content: string | null | undefined, baseUrl: string): string | null {
  if (!content) return null;
  const match = /\burl\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s;]+))/i.exec(content);
  const raw = (match?.[1] || match?.[2] || match?.[3] || "").trim();
  if (!raw) return null;
  const validated = validateSafePublicHttpUrl(decodeBasicHtmlEntities(raw), baseUrl);
  return validated.ok ? validated.url.toString() : null;
}

interface ParsedHtmlRedirectSignals {
  metaRefreshUrl: string | null;
  canonicalUrl: string | null;
  ogUrl: string | null;
  ogTitle: string | null;
  docTitle: string | null;
  metaAuthor: string | null;
  ogDescription: string | null;
  ogImage: string | null;
  anchors: Array<{ href: string; text: string; className: string }>;
  scripts: string[];
  bodyTextSnippet: string;
}

interface RuntimeHTMLRewriterElement {
  getAttribute(name: string): string | null;
  onEndTag(handler: () => void): void;
}

interface RuntimeHTMLRewriterText {
  readonly text: string;
}

interface RuntimeHTMLRewriterHandler {
  element?(element: RuntimeHTMLRewriterElement): void;
  text?(text: RuntimeHTMLRewriterText): void;
}

interface RuntimeHTMLRewriter {
  on(selector: string, handler: RuntimeHTMLRewriterHandler): RuntimeHTMLRewriter;
  transform(response: Response): Response;
}

type RuntimeHTMLRewriterConstructor = new () => RuntimeHTMLRewriter;

declare global {
  // Cloudflare Workers runtime global (undefined in Node.js unit tests)
  var HTMLRewriter: RuntimeHTMLRewriterConstructor | undefined;
}

async function extractHtmlSignalsWithRewriter(
  html: string,
  baseUrl: string
): Promise<ParsedHtmlRedirectSignals | null> {
  const HTMLRewriterCtor = globalThis.HTMLRewriter;
  if (typeof HTMLRewriterCtor !== "function") {
    return null;
  }

  let metaRefreshUrl: string | null = null;
  let canonicalUrl: string | null = null;
  let ogUrl: string | null = null;
  let ogTitle: string | null = null;
  let docTitle = "";
  let metaAuthor: string | null = null;
  let ogDescription: string | null = null;
  let ogImage: string | null = null;
  const anchors: Array<{ href: string; text: string; className: string }> = [];
  const scripts: string[] = [];
  let currentAnchor: { href: string; text: string; className: string } | null = null;
  let currentScript = "";
  let bodyTextSnippet = "";

  const rewriter = new HTMLRewriterCtor()
    .on("meta", {
      element(el: RuntimeHTMLRewriterElement) {
        const httpEquiv = (el.getAttribute("http-equiv") || "").trim().toLowerCase();
        const content = el.getAttribute("content") || "";
        if (httpEquiv === "refresh" && !metaRefreshUrl) {
          metaRefreshUrl = parseMetaRefreshTarget(content, baseUrl);
        }
        const prop = (el.getAttribute("property") || "").trim().toLowerCase();
        const name = (el.getAttribute("name") || "").trim().toLowerCase();
        if (prop === "og:url" && !ogUrl && content.trim()) {
          ogUrl = decodeBasicHtmlEntities(content);
        } else if ((prop === "og:title" || name === "twitter:title") && !ogTitle && content.trim()) {
          ogTitle = decodeBasicHtmlEntities(content);
        } else if (name === "author" && !metaAuthor && content.trim()) {
          metaAuthor = decodeBasicHtmlEntities(content);
        } else if (
          (prop === "og:description" || name === "twitter:description" || name === "description") &&
          !ogDescription &&
          content.trim()
        ) {
          ogDescription = decodeBasicHtmlEntities(content);
        } else if (
          (prop === "og:image" || name === "twitter:image" || name === "twitter:image:src") &&
          !ogImage &&
          content.trim()
        ) {
          ogImage = decodeBasicHtmlEntities(content);
        }
      },
    })
    .on('link[rel="canonical"]', {
      element(el: RuntimeHTMLRewriterElement) {
        const href = (el.getAttribute("href") || "").trim();
        if (href && !canonicalUrl) {
          canonicalUrl = decodeBasicHtmlEntities(href);
        }
      },
    })
    .on("title", {
      text(chunk: RuntimeHTMLRewriterText) {
        if (docTitle.length < 512) {
          docTitle += chunk.text;
        }
      },
    })
    .on("a[href]", {
      element(el: RuntimeHTMLRewriterElement) {
        const href = (el.getAttribute("href") || "").trim();
        const className = (el.getAttribute("class") || "").trim();
        currentAnchor = { href: decodeBasicHtmlEntities(href), text: "", className };
        anchors.push(currentAnchor);
        el.onEndTag(() => {
          currentAnchor = null;
        });
      },
      text(chunk: RuntimeHTMLRewriterText) {
        if (currentAnchor && currentAnchor.text.length < 256) {
          currentAnchor.text += chunk.text;
        }
      },
    })
    .on("script", {
      element(el: RuntimeHTMLRewriterElement) {
        currentScript = "";
        el.onEndTag(() => {
          if (currentScript.trim() && scripts.length < 20) {
            scripts.push(currentScript.slice(0, 16_384));
          }
          currentScript = "";
        });
      },
      text(chunk: RuntimeHTMLRewriterText) {
        if (currentScript.length < 16_384) {
          currentScript += chunk.text;
        }
      },
    })
    .on("body", {
      text(chunk: RuntimeHTMLRewriterText) {
        if (bodyTextSnippet.length < 2048) {
          bodyTextSnippet += chunk.text;
        }
      },
    });

  const transformed = rewriter.transform(
    new Response(html, { headers: { "Content-Type": "text/html; charset=utf-8" } })
  );
  await transformed.text();

  return {
    metaRefreshUrl,
    canonicalUrl,
    ogUrl,
    ogTitle,
    docTitle: docTitle.trim() || null,
    metaAuthor,
    ogDescription,
    ogImage,
    anchors,
    scripts,
    bodyTextSnippet: bodyTextSnippet.replace(/\s+/g, " ").trim(),
  };
}

function extractHtmlSignalsWithDom(html: string, baseUrl: string): ParsedHtmlRedirectSignals {
  const { document: doc } = parseHTML(html);

  let metaRefreshUrl: string | null = null;
  let ogUrl: string | null = null;
  let ogTitle: string | null = null;
  let metaAuthor: string | null = null;
  let ogDescription: string | null = null;
  let ogImage: string | null = null;

  for (const meta of Array.from(doc.querySelectorAll("meta"))) {
    const httpEquiv = (meta.getAttribute("http-equiv") || "").trim().toLowerCase();
    const content = meta.getAttribute("content") || "";
    if (httpEquiv === "refresh" && !metaRefreshUrl) {
      metaRefreshUrl = parseMetaRefreshTarget(content, baseUrl);
    }
    const prop = (meta.getAttribute("property") || "").trim().toLowerCase();
    const name = (meta.getAttribute("name") || "").trim().toLowerCase();
    if (prop === "og:url" && !ogUrl && content.trim()) {
      ogUrl = decodeBasicHtmlEntities(content);
    } else if ((prop === "og:title" || name === "twitter:title") && !ogTitle && content.trim()) {
      ogTitle = decodeBasicHtmlEntities(content);
    } else if (name === "author" && !metaAuthor && content.trim()) {
      metaAuthor = decodeBasicHtmlEntities(content);
    } else if (
      (prop === "og:description" || name === "twitter:description" || name === "description") &&
      !ogDescription &&
      content.trim()
    ) {
      ogDescription = decodeBasicHtmlEntities(content);
    } else if (
      (prop === "og:image" || name === "twitter:image" || name === "twitter:image:src") &&
      !ogImage &&
      content.trim()
    ) {
      ogImage = decodeBasicHtmlEntities(content);
    }
  }

  const canonicalUrl =
    doc.querySelector('link[rel="canonical"]')?.getAttribute("href")?.trim() || null;
  const docTitle = (doc.querySelector("title")?.textContent || "").replace(/\s+/g, " ").trim() || null;

  const anchors = Array.from(doc.querySelectorAll("a[href]")).map((a) => ({
    href: decodeBasicHtmlEntities((a.getAttribute("href") || "").trim()),
    text: (a.textContent || "").replace(/\s+/g, " ").trim(),
    className: (a.getAttribute("class") || "").trim(),
  }));

  const scripts = Array.from(doc.querySelectorAll("script"))
    .slice(0, 20)
    .map((s) => (s.textContent || "").slice(0, 16_384))
    .filter((s) => s.trim().length > 0);

  const bodyTextSnippet = (doc.body?.textContent || "")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 2048);

  return {
    metaRefreshUrl,
    canonicalUrl,
    ogUrl,
    ogTitle,
    docTitle,
    metaAuthor,
    ogDescription,
    ogImage,
    anchors,
    scripts,
    bodyTextSnippet,
  };
}

async function parseHtmlRedirectSignals(
  html: string,
  baseUrl: string
): Promise<{ signals: ParsedHtmlRedirectSignals; usedHtmlRewriter: boolean }> {
  const viaRewriter = await extractHtmlSignalsWithRewriter(html, baseUrl);
  if (viaRewriter) {
    return { signals: viaRewriter, usedHtmlRewriter: true };
  }
  return { signals: extractHtmlSignalsWithDom(html, baseUrl), usedHtmlRewriter: false };
}

// ---------------------------------------------------------------------------
// Sanctioned Domain Adapters (Apple News, Techmeme; extensible registry)
// ---------------------------------------------------------------------------

function isAppleWrapperHost(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/^www\./, "");
  return (
    host === "apple.news" ||
    host.endsWith(".apple.news") ||
    host === "apple.com" ||
    host.endsWith(".apple.com")
  );
}

function isAppleNewsAssetIconUrl(urlStr: string | null | undefined): boolean {
  if (!urlStr) return false;
  const lower = urlStr.toLowerCase();
  return (
    lower.includes("apple.news/images/") ||
    lower.includes("appicon_v") ||
    lower.includes("apple-touch-icon") ||
    lower.includes("/images/favicon.ico")
  );
}

function cleanAppleNewsTitle(rawTitle: string | null, publisher: string | null): string | null {
  if (!rawTitle) return null;
  let cleaned = rawTitle.replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  if (publisher) {
    const suffixPattern = new RegExp(`\\s*[—–|-]\\s*${publisher.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*$`, "i");
    cleaned = cleaned.replace(suffixPattern, "").trim();
  }
  return cleaned || rawTitle.trim();
}

function extractAppleNewsJsRedirectUrl(scripts: string[], baseUrl: string): string | null {
  // Deterministic string-literal extraction from Apple News known redirect helpers.
  // NEVER evaluates or executes page scripts.
  const patterns = [
    /\bredirectToUrlAfterTimeout\s*\(\s*["'](https?:\/\/[^"']+)["']/i,
    /\bredirectToUrl\s*\(\s*["'](https?:\/\/[^"']+)["']/i,
    /\btop\.location\.replace\s*\(\s*["'](https?:\/\/[^"']+)["']/i,
    /\bwindow\.location(?:\.href)?\s*=\s*["'](https?:\/\/[^"']+)["']/i,
  ];
  for (const script of scripts) {
    for (const re of patterns) {
      const m = re.exec(script);
      if (!m?.[1]) continue;
      const candidate = decodeBasicHtmlEntities(m[1]);
      const validated = validateSafePublicHttpUrl(candidate, baseUrl);
      if (validated.ok && !isAppleWrapperHost(validated.url.hostname)) {
        return validated.url.toString();
      }
    }
  }
  return null;
}

export const appleNewsAdapter: UrlResolverAdapter = {
  name: "apple_news",
  providerLabel: "domain_adapter_apple_news",

  matches(url: URL): boolean {
    const host = url.hostname.toLowerCase();
    return host === "apple.news" || host.endsWith(".apple.news");
  },

  async extractFromHtml(html: string, url: URL): Promise<AdapterMatch | null> {
    const { signals } = await parseHtmlRedirectSignals(html, url.toString());
    const baseUrl = url.toString();

    const bodyLower = signals.bodyTextSnippet.toLowerCase();
    const isInterstitialShell =
      bodyLower.includes("opening story") ||
      bodyLower.includes("if the story doesn’t open") ||
      bodyLower.includes("if the story doesn't open") ||
      bodyLower.includes("learn more about apple news") ||
      bodyLower.includes("apple news") ||
      html.includes("applenewss:///");

    const publisher = signals.metaAuthor?.trim() || null;
    const rawTitle = signals.docTitle || signals.ogTitle || null;
    const cleanTitle = cleanAppleNewsTitle(rawTitle, publisher);
    const safeOgImage =
      signals.ogImage && !isAppleNewsAssetIconUrl(signals.ogImage)
        ? (() => {
            const v = validateSafePublicHttpUrl(signals.ogImage!, baseUrl);
            return v.ok ? v.url.toString() : null;
          })()
        : null;

    const wrapperMeta: WrapperMetadata = {
      title: cleanTitle,
      publisher,
      description: signals.ogDescription || null,
      imageUrl: safeOgImage,
    };

    // Priority 1: Explicit "Click here" / "Tap here" or external story anchor in Apple News HTML
    const prioritizedAnchors = [
      ...signals.anchors.filter((a) => /click here|tap here/i.test(a.text)),
      ...signals.anchors.filter(
        (a) => !/click here|tap here/i.test(a.text) && !/\bmore\b/i.test(a.className)
      ),
    ];
    for (const anchor of prioritizedAnchors) {
      if (!anchor.href || anchor.href.startsWith("applenewss:")) continue;
      const validated = validateSafePublicHttpUrl(anchor.href, baseUrl);
      if (validated.ok && !isAppleWrapperHost(validated.url.hostname)) {
        return {
          targetUrl: validated.url.toString(),
          interstitialDetected: true,
          wrapperMeta,
        };
      }
    }

    // Priority 2: Known deterministic JS redirect literal in Apple News <script>
    const jsTarget = extractAppleNewsJsRedirectUrl(signals.scripts, baseUrl);
    if (jsTarget) {
      return {
        targetUrl: jsTarget,
        interstitialDetected: true,
        wrapperMeta,
      };
    }

    // Priority 3: <meta http-equiv="refresh">
    if (signals.metaRefreshUrl) {
      const validated = validateSafePublicHttpUrl(signals.metaRefreshUrl, baseUrl);
      if (validated.ok && !isAppleWrapperHost(validated.url.hostname)) {
        return {
          targetUrl: validated.url.toString(),
          interstitialDetected: true,
          wrapperMeta,
        };
      }
    }

    // Priority 4: External canonical / og:url (never apple.news or apple.com)
    for (const metaCandidate of [signals.canonicalUrl, signals.ogUrl]) {
      if (!metaCandidate) continue;
      const validated = validateSafePublicHttpUrl(metaCandidate, baseUrl);
      if (validated.ok && !isAppleWrapperHost(validated.url.hostname)) {
        return {
          targetUrl: validated.url.toString(),
          interstitialDetected: true,
          wrapperMeta,
        };
      }
    }

    // Apple News interstitial with no resolvable external publisher URL (e.g. Apple News+ exclusive or Not Found)
    return {
      targetUrl: null,
      interstitialDetected: isInterstitialShell || true,
      wrapperMeta,
      reason: "apple_news_no_external_url",
    };
  },
};

export const techmemeAdapter: UrlResolverAdapter = {
  name: "techmeme",
  providerLabel: "domain_adapter_techmeme",

  matches(url: URL): boolean {
    const host = url.hostname.toLowerCase();
    if (host !== "techmeme.com" && host !== "www.techmeme.com") return false;
    return /^\/(\d{6})\/p(\d+)\b/i.test(url.pathname);
  },

  async resolveBeforeFetch(url: URL, fetchFn: typeof fetch): Promise<AdapterMatch | null> {
    const pathMatch = /^\/(\d{6})\/p(\d+)\b/i.exec(url.pathname);
    if (!pathMatch) return null;
    const anchorToken = `${pathMatch[1]}/p${pathMatch[2]}`;
    try {
      const feedResp = await fetchFn("https://www.techmeme.com/feed.xml", {
        headers: { "User-Agent": RESOLVER_DESKTOP_USER_AGENT, Accept: "application/rss+xml, text/xml" },
      });
      if (!feedResp.ok) return null;
      const xml = await feedResp.text();
      const parsedFeed = parseCanonicalFeed(xml, "https://www.techmeme.com/feed.xml");
      if (parsedFeed) {
        const tokenLower = anchorToken.toLowerCase();
        for (const entry of parsedFeed.entries) {
          const desc = entry.summary_html || entry.summary_text || "";
          const haystack = `${entry.url} ${entry.guid || ""} ${desc}`.toLowerCase();
          if (!haystack.includes(tokenLower)) continue;
          const headlineMatch =
            /<span\b[^>]*>\s*<b\b[^>]*>\s*<a\b[^>]*\bhref\s*=\s*["']([^"']+)["']/i.exec(desc);
          const candidate = headlineMatch?.[1]?.trim();
          if (candidate) {
            const validated = validateSafePublicHttpUrl(candidate, url.toString());
            if (validated.ok && !/^(?:www\.)?techmeme\.com$/i.test(validated.url.hostname)) {
              return { targetUrl: validated.url.toString(), interstitialDetected: true };
            }
          }
        }
      }
    } catch {
      // Fall through to HTML inspection
    }
    return null;
  },

  async extractFromHtml(html: string, url: URL): Promise<AdapterMatch | null> {
    const pathMatch = /^\/(\d{6})\/p(\d+)\b/i.exec(url.pathname);
    if (!pathMatch) return null;
    const anchorId = `a${pathMatch[1]}p${pathMatch[2]}`;
    const idIdx = html.toLowerCase().indexOf(anchorId.toLowerCase());
    if (idIdx < 0) return null;
    const slice = html.slice(idIdx, idIdx + 4000);
    const linkMatch =
      /<a\b[^>]*class\s*=\s*["'][^"']*ourh[^"']*["'][^>]*\bhref\s*=\s*["']([^"']+)["']/i.exec(slice) ||
      /<a\b[^>]*\bhref\s*=\s*["'](https?:\/\/(?!www\.techmeme\.com|techmeme\.com)[^"']+)["'][^>]*class\s*=\s*["'][^"']*ourh/i.exec(
        slice
      );
    if (linkMatch?.[1]) {
      const validated = validateSafePublicHttpUrl(decodeBasicHtmlEntities(linkMatch[1]), url.toString());
      if (validated.ok && !/^(?:www\.)?techmeme\.com$/i.test(validated.url.hostname)) {
        return { targetUrl: validated.url.toString(), interstitialDetected: true };
      }
    }
    return null;
  },
};

/**
 * Extensible registry of URL Resolver domain adapters.
 * Future adapters (Google News, URL shorteners, newsletter trackers) register here
 * once verified with real response fixtures.
 */
export const URL_RESOLVER_ADAPTERS: readonly UrlResolverAdapter[] = [
  appleNewsAdapter,
  techmemeAdapter,
];

export function matchUrlResolverAdapter(url: URL): UrlResolverAdapter | null {
  for (const adapter of URL_RESOLVER_ADAPTERS) {
    if (adapter.matches(url)) {
      return adapter;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Safe Bounded Fetch Helper
// ---------------------------------------------------------------------------

async function fetchHopSafe(
  targetUrl: string,
  fetchFn: typeof fetch,
  timeoutMs: number
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    // Strictly never forward Cookie, Authorization, or X-Worker-Secret headers to third-party origins.
    return await fetchFn(targetUrl, {
      method: "GET",
      redirect: "manual",
      signal: controller.signal,
      headers: {
        "User-Agent": RESOLVER_DESKTOP_USER_AGENT,
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,text/markdown;q=0.8,*/*;q=0.7",
        "Accept-Language": "en-US,en;q=0.9",
        "Cache-Control": "no-cache",
      },
    });
  } finally {
    clearTimeout(timer);
  }
}

async function readBoundedHtml(resp: Response, maxBytes: number, timeoutMs: number): Promise<string> {
  if (!resp.body) {
    const text = await resp.text();
    return text.slice(0, maxBytes);
  }
  const reader = resp.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  const deadline = Date.now() + Math.max(1, timeoutMs);
  try {
    while (total < maxBytes) {
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 0) {
        throw new Error("body_timeout");
      }
      let timer: ReturnType<typeof setTimeout> | null = null;
      const readPromise = reader.read();
      readPromise.catch(() => {});
      const timeoutPromise = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error("body_timeout")), remainingMs);
      });
      let readResult: ReadableStreamReadResult<Uint8Array>;
      try {
        readResult = await Promise.race([readPromise, timeoutPromise]);
      } finally {
        if (timer) clearTimeout(timer);
      }
      const { done, value } = readResult;
      if (done || !value) break;
      const remaining = maxBytes - total;
      if (value.byteLength > remaining) {
        chunks.push(value.subarray(0, remaining));
        total += remaining;
        break;
      }
      chunks.push(value);
      total += value.byteLength;
    }
  } finally {
    reader.cancel().catch(() => {});
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(merged);
}

// ---------------------------------------------------------------------------
// Paid Firecrawl Fallback (ONLY when free resolution fails & policy allows)
// ---------------------------------------------------------------------------

async function resolveUrlViaFirecrawlFallback(
  sourceUrl: string,
  sourceHost: string,
  env: UrlResolverEnv | undefined,
  fetchFn: typeof fetch,
  timeoutMs: number = FIRECRAWL_RESOLVE_TIMEOUT_MS
): Promise<{
  targetUrl: string | null;
  scrapeData?: FirecrawlScrapePayload;
  reason?: string;
}> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured") {
    return { targetUrl: null, reason: "firecrawl_unconfigured" };
  }
  try {
    const response = await firecrawlFetchJson(transport, "/scrape", {
      timeoutMs,
      fetchFn,
      body: {
        url: sourceUrl,
        formats: ["markdown", "html"],
        onlyMainContent: true,
      },
    });
    if (!response.ok) {
      return { targetUrl: null, reason: response.status ? `firecrawl_http_${response.status}` : "firecrawl_error" };
    }
    const payload = response.data as {
      success?: boolean;
      data?: {
        html?: string;
        markdown?: string;
        metadata?: Record<string, unknown>;
      };
    } | null;
    const data = payload?.data;
    if (!data) {
      return { targetUrl: null, reason: "firecrawl_empty_data" };
    }
    const meta = data.metadata || {};
    const candidates = [meta.url, meta.ogUrl, meta.sourceURL, meta.canonicalUrl]
      .filter((v): v is string => typeof v === "string" && v.trim().length > 0);

    for (const candidate of candidates) {
      const validated = validateSafePublicHttpUrl(candidate, sourceUrl);
      if (!validated.ok) continue;
      const candHost = validated.url.hostname.toLowerCase();
      if (candHost !== sourceHost.toLowerCase() && !isAppleWrapperHost(candHost)) {
        return {
          targetUrl: validated.url.toString(),
          scrapeData: {
            html: data.html,
            markdown: data.markdown,
            metadata: meta,
          },
        };
      }
    }
    return { targetUrl: null, reason: "firecrawl_no_external_target" };
  } catch (err) {
    const msg = err instanceof Error ? err.name : "firecrawl_error";
    return { targetUrl: null, reason: msg === "AbortError" ? "firecrawl_timeout" : "firecrawl_error" };
  }
}

// ---------------------------------------------------------------------------
// Telemetry Helper (zero credentials/tokens)
// ---------------------------------------------------------------------------

function emitUrlResolutionTelemetry(
  result: UrlResolutionResult,
  env?: UrlResolverEnv,
  ctx?: ExecutionContext
): void {
  let sourceDomain = "";
  let resolvedDomain = "";
  try {
    sourceDomain = new URL(result.sourceUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    sourceDomain = "";
  }
  try {
    resolvedDomain = new URL(result.resolvedUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    resolvedDomain = "";
  }
  capturePostHogEvent(
    env,
    "url_resolution_completed",
    {
      status: result.status,
      provider: result.provider,
      adapter_name: result.adapterName,
      hop_count: result.hops.length,
      cache_hit: result.cacheHit,
      latency_ms: result.latencyMs,
      credits_used: result.creditsUsed,
      fallback_reason: result.fallbackReason,
      interstitial_detected: result.interstitialDetected,
      changed: result.changed,
      source_domain: sourceDomain,
      resolved_domain: resolvedDomain,
    },
    ctx
  );
}

// ---------------------------------------------------------------------------
// Main Unified URL Resolver Entrypoint
// ---------------------------------------------------------------------------

export async function resolveCanonicalUrl(
  rawUrl: string,
  env?: UrlResolverEnv,
  ctx?: ExecutionContext,
  options?: ResolveUrlOptions
): Promise<UrlResolutionResult> {
  const startedAt = Date.now();
  const fetchFn = options?.fetchFn ?? globalThis.fetch;
  const forceRefresh = options?.forceRefresh === true;
  const isDiscoverContext = options?.context === "discover";

  const initialValidation = validateSafePublicHttpUrl(rawUrl);
  if (!initialValidation.ok) {
    const blocked: UrlResolutionResult = {
      sourceUrl: rawUrl.trim(),
      resolvedUrl: rawUrl.trim(),
      changed: false,
      status: "blocked",
      provider: "none",
      adapterName: null,
      hops: [],
      cacheHit: false,
      latencyMs: Date.now() - startedAt,
      creditsUsed: 0,
      fallbackReason: initialValidation.reason,
      interstitialDetected: false,
    };
    emitUrlResolutionTelemetry(blocked, env, ctx);
    return blocked;
  }

  const sourceUrl = initialValidation.url.toString();
  const initialAdapter = matchUrlResolverAdapter(initialValidation.url);

  // 1. Check R2 URL Resolution Cache (source URL -> resolved canonical URL)
  const bucket = env?.CONTENT_BUCKET;
  let cacheKey: string | null = null;
  if (bucket) {
    const normalizedKey = normalizeUrlForResolverCache(sourceUrl);
    const hash = await sha256Hex(normalizedKey);
    cacheKey = `cache/url-resolve/v1/${hash}.json`;
    if (!forceRefresh) {
      try {
        const cachedObj = await bucket.get(cacheKey);
        if (cachedObj) {
          const cached = (await cachedObj.json()) as CachedUrlResolution;
          const cachedAt = typeof cached._cached_at === "number" ? cached._cached_at : 0;
          const ttl =
            cached.status === "resolved" || cached.status === "direct"
              ? URL_RESOLVER_POSITIVE_CACHE_TTL_MS
              : URL_RESOLVER_NEGATIVE_CACHE_TTL_MS;
          if (cachedAt > 0 && Date.now() - cachedAt < ttl) {
            // Re-validate cached target URL to prevent cache poisoning
            const recheck = validateSafePublicHttpUrl(cached.resolvedUrl);
            if (recheck.ok) {
              const hitResult: UrlResolutionResult = {
                sourceUrl,
                resolvedUrl: recheck.url.toString(),
                changed: cached.changed,
                status: cached.status,
                provider: "cache",
                adapterName: cached.adapterName,
                hops: Array.isArray(cached.hops) ? cached.hops : [],
                cacheHit: true,
                latencyMs: Date.now() - startedAt,
                creditsUsed: 0,
                fallbackReason: cached.fallbackReason,
                interstitialDetected: Boolean(cached.interstitialDetected),
                wrapperMeta: cached.wrapperMeta,
              };
              emitUrlResolutionTelemetry(hitResult, env, ctx);
              return hitResult;
            }
          }
        }
      } catch {
        // Cache miss / read error falls through cleanly
      }
    }
  }

  const hops: UrlResolutionHop[] = [];
  const visited = new Set<string>([normalizeUrlForResolverCache(sourceUrl)]);
  let currentUrl = initialValidation.url;
  let activeAdapter: UrlResolverAdapter | null = initialAdapter;
  let providerUsed: UrlResolutionProvider = "native_http";
  let wrapperMeta: WrapperMetadata | undefined;
  let interstitialDetected = false;
  let prefetchedHtml: string | undefined;
  let prefetchedContentType: string | undefined;
  let status: UrlResolutionStatus = "direct";
  let fallbackReason: string | null = null;
  let creditsUsed = 0;
  let firecrawlScrapeData: FirecrawlScrapePayload | undefined;
  const maxHtmlBytes = Math.max(16 * 1024, Math.min(options?.maxHtmlBytes ?? URL_RESOLVER_MAX_HTML_BYTES, URL_RESOLVER_MAX_HTML_BYTES));

  const deadline = startedAt + Math.max(50, options?.totalTimeoutMs ?? URL_RESOLVER_TOTAL_TIMEOUT_MS);

  // 2. Optional adapter pre-fetch resolution (e.g. Techmeme RSS lookup)
  if (activeAdapter?.resolveBeforeFetch) {
    try {
      const preMatch = await activeAdapter.resolveBeforeFetch(currentUrl, fetchFn);
      if (preMatch?.targetUrl) {
        const validated = validateSafePublicHttpUrl(preMatch.targetUrl, currentUrl.toString());
        if (validated.ok) {
          hops.push({
            url: validated.url.toString(),
            status: 200,
            kind: "adapter_extract",
          });
          currentUrl = validated.url;
          providerUsed = activeAdapter.providerLabel;
          interstitialDetected = preMatch.interstitialDetected;
          if (preMatch.wrapperMeta) wrapperMeta = preMatch.wrapperMeta;
          status = "resolved";
          const result: UrlResolutionResult = {
            sourceUrl,
            resolvedUrl: currentUrl.toString(),
            changed: currentUrl.toString() !== sourceUrl,
            status,
            provider: providerUsed,
            adapterName: activeAdapter.name,
            hops,
            cacheHit: false,
            latencyMs: Date.now() - startedAt,
            creditsUsed: 0,
            fallbackReason: null,
            interstitialDetected,
            wrapperMeta,
          };
          await persistResolutionCache(bucket, cacheKey, result, ctx);
          emitUrlResolutionTelemetry(result, env, ctx);
          return result;
        }
      }
    } catch {
      // Fall through to native HTTP resolution
    }
  }

  // 3. Free-First Native HTTP + Safe Hop-by-Hop Redirect + HTMLRewriter / Adapter Inspection
  // For non-adapter normal URLs, we only need to run resolver network fetch if:
  // - It matches a domain adapter (Apple News, Techmeme, etc.), OR
  // - It is called explicitly for full URL resolution.
  // Actually, running hop-by-hop safe fetch here ALSO handles HTTP 301/302/303/307/308 & meta-refresh
  // for ALL URLs, and returns `prefetchedHtml` so `extract.ts` does NOT fetch the URL twice!
  let metaRefreshCount = 0;

  for (let hopIdx = 0; hopIdx <= URL_RESOLVER_MAX_HOPS; hopIdx++) {
    const remainingMs = deadline - Date.now();
    if (remainingMs <= 200) {
      status = "failed";
      fallbackReason = "resolver_timeout";
      break;
    }

    const hopAdapter = matchUrlResolverAdapter(currentUrl);
    if (hopAdapter && !activeAdapter) {
      activeAdapter = hopAdapter;
    }

    let resp: Response;
    try {
      resp = await fetchHopSafe(
        currentUrl.toString(),
        fetchFn,
        Math.min(URL_RESOLVER_HOP_TIMEOUT_MS, remainingMs)
      );
    } catch (err) {
      status = "failed";
      fallbackReason =
        err instanceof Error && err.name === "AbortError" ? "hop_timeout" : "network_error";
      break;
    }

    // Handle HTTP 301/302/303/307/308 manually with SSRF + cycle checks on every hop
    if (HTTP_REDIRECT_STATUSES.has(resp.status)) {
      const location = resp.headers.get("location");
      // Drain/cancel body to avoid leaking connections
      resp.body?.cancel().catch(() => {});
      if (!location) {
        status = "failed";
        fallbackReason = "redirect_missing_location";
        break;
      }
      if (hopIdx >= URL_RESOLVER_MAX_HOPS) {
        status = "blocked";
        fallbackReason = "too_many_redirects";
        break;
      }
      const nextValidation = validateSafePublicHttpUrl(location, currentUrl.toString());
      if (!nextValidation.ok) {
        status = "blocked";
        fallbackReason = `unsafe_redirect_${nextValidation.reason}`;
        break;
      }
      const nextNormalized = normalizeUrlForResolverCache(nextValidation.url.toString());
      if (visited.has(nextNormalized)) {
        status = "blocked";
        fallbackReason = "redirect_loop";
        break;
      }
      visited.add(nextNormalized);
      hops.push({
        url: nextValidation.url.toString(),
        status: resp.status,
        kind: "http_redirect",
      });
      currentUrl = nextValidation.url;
      providerUsed = "native_http";
      status = "resolved";
      continue;
    }

    // Non-2xx status
    if (!resp.ok) {
      resp.body?.cancel().catch(() => {});
      status = "failed";
      fallbackReason = `http_${resp.status}`;
      break;
    }

    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    const isHtml =
      !contentType ||
      contentType.includes("text/html") ||
      contentType.includes("application/xhtml+xml");
    const isMarkdown =
      contentType.includes("text/markdown") || contentType.includes("text/x-markdown");

    if (isMarkdown) {
      try {
        prefetchedHtml = await readBoundedHtml(resp, maxHtmlBytes, deadline - Date.now());
      } catch {
        status = "failed";
        fallbackReason = "body_timeout";
        break;
      }
      prefetchedContentType = contentType;
      status = hops.length > 0 ? "resolved" : "direct";
      break;
    }

    if (!isHtml) {
      resp.body?.cancel().catch(() => {});
      status = hops.length > 0 ? "resolved" : "direct";
      break;
    }

    let html: string;
    try {
      html = await readBoundedHtml(resp, maxHtmlBytes, deadline - Date.now());
    } catch {
      status = "failed";
      fallbackReason = "body_timeout";
      break;
    }

    // 3a. Domain adapter deterministic extraction (e.g. Apple News 200 interstitial)
    if (hopAdapter?.extractFromHtml) {
      const match = await hopAdapter.extractFromHtml(html, currentUrl);
      if (match) {
        interstitialDetected = interstitialDetected || match.interstitialDetected;
        if (match.wrapperMeta) {
          wrapperMeta = match.wrapperMeta;
        }
        if (match.targetUrl) {
          const nextValidation = validateSafePublicHttpUrl(match.targetUrl, currentUrl.toString());
          if (!nextValidation.ok) {
            status = "blocked";
            fallbackReason = `unsafe_adapter_target_${nextValidation.reason}`;
            break;
          }
          const nextNormalized = normalizeUrlForResolverCache(nextValidation.url.toString());
          if (visited.has(nextNormalized)) {
            status = "blocked";
            fallbackReason = "redirect_loop";
            break;
          }
          visited.add(nextNormalized);
          hops.push({
            url: nextValidation.url.toString(),
            status: 200,
            kind: "adapter_extract",
          });
          currentUrl = nextValidation.url;
          providerUsed = hopAdapter.providerLabel;
          status = "resolved";
          // Stop here once an interstitial adapter has resolved to the real publisher URL:
          // downstream `extract.ts` will evaluate paywall policy BEFORE fetching the publisher!
          // (Avoids fetching a paywalled publisher like wsj.com unnecessarily.)
          break;
        } else {
          status = "unresolved";
          fallbackReason = match.reason || `${hopAdapter.name}_unresolved`;
          break;
        }
      }
    }

    // 3b. Generic <meta http-equiv="refresh"> detection for 200 interstitial pages
    if (metaRefreshCount < 2 && /http-equiv\s*=\s*["']?refresh/i.test(html.slice(0, 8192))) {
      const { signals, usedHtmlRewriter } = await parseHtmlRedirectSignals(html, currentUrl.toString());
      if (signals.metaRefreshUrl) {
        const nextValidation = validateSafePublicHttpUrl(signals.metaRefreshUrl, currentUrl.toString());
        if (!nextValidation.ok) {
          status = "blocked";
          fallbackReason = `unsafe_meta_refresh_${nextValidation.reason}`;
          break;
        }
        const nextNormalized = normalizeUrlForResolverCache(nextValidation.url.toString());
        if (visited.has(nextNormalized)) {
          status = "blocked";
          fallbackReason = "redirect_loop";
          break;
        }
        visited.add(nextNormalized);
        metaRefreshCount += 1;
        hops.push({
          url: nextValidation.url.toString(),
          status: 200,
          kind: "meta_refresh",
        });
        currentUrl = nextValidation.url;
        providerUsed = usedHtmlRewriter ? "html_rewriter" : "native_http";
        status = "resolved";
        continue;
      }
    }

    // Final 200 HTML reached! Pass along to avoid double-fetching in extract.ts
    prefetchedHtml = html;
    prefetchedContentType = contentType;
    status = hops.length > 0 ? "resolved" : "direct";
    break;
  }

  // 4. Paid Firecrawl Fallback — ONLY when free resolution failed/unresolved on an adapter/interstitial URL
  //    AND budget/policy gate explicitly allows paid fallback.
  const allowPaidFallback =
    (env?.ALLOW_PAID_EXTRACTION_FALLBACK || "").trim().toLowerCase() === "true";
  const firecrawlTransport = resolveFirecrawlTransport(env);
  const firecrawlEndpoint = firecrawlTransport.baseUrl
    ? `${firecrawlTransport.baseUrl}/scrape`
    : undefined;
  const firecrawlFallbackEligible =
    (status === "unresolved" || status === "failed") &&
    Boolean(activeAdapter) &&
    !isDiscoverContext &&
    allowPaidFallback;
  const firecrawlGate =
    firecrawlFallbackEligible && firecrawlTransport.mode !== "unconfigured"
      ? admitEdgeExtractionFallback(env, {
          skuId: "firecrawl:cloud",
          isDiscoverContext,
          allowPaidExtractionFallback: allowPaidFallback,
          endpoint: firecrawlEndpoint,
        })
      : { allowed: false as const };
  const firecrawlRemainingMs = deadline - Date.now();
  const shouldTryFirecrawlFallback = firecrawlFallbackEligible && firecrawlGate.allowed;

  if (shouldTryFirecrawlFallback) {
    if (firecrawlRemainingMs <= 200) {
      status = "failed";
      fallbackReason = "resolver_timeout";
    } else {
      const fc = await resolveUrlViaFirecrawlFallback(
        sourceUrl,
        initialValidation.url.hostname,
        env,
        fetchFn,
        Math.min(FIRECRAWL_RESOLVE_TIMEOUT_MS, firecrawlRemainingMs)
      );
      creditsUsed = 1;
      if (fc.targetUrl) {
        const nextValidation = validateSafePublicHttpUrl(fc.targetUrl, sourceUrl);
        if (nextValidation.ok) {
          hops.push({
            url: nextValidation.url.toString(),
            status: 200,
            kind: "firecrawl_metadata",
          });
          currentUrl = nextValidation.url;
          providerUsed = "firecrawl_fallback";
          status = "resolved";
          fallbackReason = null;
          firecrawlScrapeData = fc.scrapeData;
        } else {
          status = "blocked";
          fallbackReason = `unsafe_firecrawl_target_${nextValidation.reason}`;
        }
      } else {
        fallbackReason = fc.reason || fallbackReason || "firecrawl_fallback_failed";
      }
    }
  }

  const finalResult: UrlResolutionResult = {
    sourceUrl,
    resolvedUrl: currentUrl.toString(),
    changed: currentUrl.toString() !== sourceUrl,
    status,
    provider: providerUsed,
    adapterName: activeAdapter?.name ?? null,
    hops,
    cacheHit: false,
    latencyMs: Date.now() - startedAt,
    creditsUsed,
    fallbackReason,
    interstitialDetected,
    wrapperMeta,
    prefetchedHtml,
    prefetchedContentType,
    firecrawlScrapeData,
  };

  // Cache positive resolutions (24h) and negative resolutions (5m), never blocked/SSRF
  if (finalResult.status !== "blocked") {
    await persistResolutionCache(bucket, cacheKey, finalResult, ctx);
  }
  emitUrlResolutionTelemetry(finalResult, env, ctx);
  return finalResult;
}

async function persistResolutionCache(
  bucket: R2Bucket | undefined,
  cacheKey: string | null,
  result: UrlResolutionResult,
  ctx?: ExecutionContext
): Promise<void> {
  if (!bucket || !cacheKey) return;
  if (result.status === "blocked") return;
  const record: CachedUrlResolution = {
    sourceUrl: result.sourceUrl,
    resolvedUrl: result.resolvedUrl,
    changed: result.changed,
    status: result.status,
    provider: result.provider,
    adapterName: result.adapterName,
    hops: result.hops,
    fallbackReason: result.fallbackReason,
    interstitialDetected: result.interstitialDetected,
    wrapperMeta: result.wrapperMeta,
    _cached_at: Date.now(),
  };
  await scheduleR2Write(
    ctx,
    bucket.put(cacheKey, JSON.stringify(record), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    })
  );
}
