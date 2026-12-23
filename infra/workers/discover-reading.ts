import { parseHTML } from "linkedom/worker";
import type { DiscoverCatalogSnapshot, DiscoverEnv } from "./discover";
import { BROWSER_USER_AGENT, isLowResOrRejectedCoverUrl, normalizeCoverImageUrl } from "./discover-media";
import { DISCOVER_CATALOG_R2_KEY } from "./discover-metadata";
import { discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import {
  countEffectiveWords,
  extractArticleFromHtml,
  isBlocklistedDomain,
  PUBLIC_PAYWALL_BANNER_SELECTOR,
  PUBLIC_PAYWALL_PHRASE_RE,
  type WebExtractResponse,
} from "./extract";
import { extractFigureCaptionsFromDom } from "./markdown-content";
import {
  articleRedirect,
  canonicalPublisherHost,
  hasSameArticlePathContinuity,
  publicArticleUrl,
  publisherAddress,
} from "./article-address";
import { validateSafePublicHttpUrl } from "./url-safety";
import { readBoundedHtml } from "./url-resolver";
import { READING_PREFIX, storedArticleDigests, readingDigest, readingKey, reviewedArticle, firstPartyArticle, validPublicText } from "./public-reading";

export type ReadingJob = { kind: "discover_reading"; urls?: string[]; audit?: boolean };

export function reviewedReadingItem(item: DiscoverCatalogSnapshot["items"][number]) {
  return item.jev_triage_action !== "suppress_from_discover" && reviewedArticle(item.canonical_url);
}

// Only the internal queue can request a dry run. Do not grant a serving exception,
// store the response, or follow tracking links while diagnosing origin failures.
const diagnosticHosts = new Set([
  "www.caixinglobal.com", "www.latimes.com", "www.theglobeandmail.com", "foreignpolicy.com",
  "venturebeat.com", "www.politico.com", "www.nytimes.com", "www.newyorker.com",
  "www.fastcompany.com", "www.inc.com", "www.project-syndicate.org", "www.nationalgeographic.com",
  "www.axios.com", "www.businessinsider.com", "www.forbes.com", "www.cnn.com", "www.marketwatch.com",
  "www.newscientist.com", "www.newstatesman.com", "www.scientificamerican.com", "www.thehindu.com",
  "www.vanityfair.com", "fortune.com",
]);

function diagnosticUrl(url: string): boolean {
  try {
    const u = new URL(url);
    return u.protocol === "https:" && !u.username && !u.password && !u.port && !u.search && !u.hash &&
      diagnosticHosts.has(u.hostname) &&
      (/^\/[a-zA-Z0-9_-]+\/[a-zA-Z0-9_./-]+$/.test(u.pathname) ||
        (["www.businessinsider.com", "www.vanityfair.com"].includes(u.hostname) && /^\/[a-z0-9-]{25,}$/.test(u.pathname))) &&
      !/preview|unlock|subscribe|login|account|sign-in|\/api\//i.test(u.pathname);
  } catch { return false; }
}

const READERPOD_USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";
const STANDARD_ACCEPT_HEADER = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8";

export function isSamePublisherArticleUrl(candidateUrl: string, targetUrl: string): boolean {
  if (!publicArticleUrl(candidateUrl)) return false;
  const candidateHost = canonicalPublisherHost(candidateUrl);
  const targetHost = canonicalPublisherHost(targetUrl);
  if (!candidateHost || candidateHost !== targetHost) return false;
  try {
    const candidatePath = new URL(candidateUrl).pathname;
    const targetPath = new URL(targetUrl).pathname;
    return hasSameArticlePathContinuity(candidatePath, targetPath);
  } catch {
    return false;
  }
}

export function isReadingPolicyBlocked(url: string, env: DiscoverEnv): boolean {
  return isBlocklistedDomain(url, env.EXTRACTION_DOMAIN_BLOCKLIST, env.EXTRACTION_BLOCKLIST_EXTRA) ||
    discoverOwnerPaywallUrl(url);
}

export type RecoverableOriginReason =
  | "http_403"
  | "http_520"
  | "http_429"
  | "bot_challenge"
  | "js_shell"
  | "shortfall"
  | "incomplete_html"
  | "transient";

const RECOVERABLE_ORIGIN_REASON_SET = new Set<string>([
  "http_403",
  "http_520",
  "http_429",
  "bot_challenge",
  "js_shell",
  "shortfall",
  "incomplete_html",
  "transient",
]);

export function isRecoverableOriginReason(reason: string): reason is RecoverableOriginReason {
  return RECOVERABLE_ORIGIN_REASON_SET.has(reason);
}

const MAX_PROOF_COVER_URL_LENGTH = 512;
const MAX_PROOF_PUBLISHED_AT_LENGTH = 40;
const ISO_DATE_PREFIX_RE = /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

function hasSafePhotonOriginIfWrapped(parsed: URL): boolean {
  if (!/^i[0-2]\.wp\.com$/i.test(parsed.hostname)) return true;
  const firstRawSegment = parsed.pathname.split("/").filter(Boolean)[0];
  if (!firstRawSegment) return false;
  let originHost: string;
  try {
    originHost = decodeURIComponent(firstRawSegment).trim();
  } catch {
    return false;
  }
  if (!originHost || /[@\s\\]/.test(originHost)) return false;
  const wrappedCheck = validateSafePublicHttpUrl(`https://${originHost}/`);
  return wrappedCheck.ok && wrappedCheck.url.protocol === "https:" && !wrappedCheck.url.username && !wrappedCheck.url.password;
}

export function validProofCoverUrl(rawUrl: string | null | undefined): string | null {
  if (typeof rawUrl !== "string") return null;
  const trimmed = rawUrl.trim();
  if (!trimmed || !trimmed.toLowerCase().startsWith("https://")) return null;
  const rawSafe = validateSafePublicHttpUrl(trimmed);
  if (
    !rawSafe.ok ||
    rawSafe.url.protocol !== "https:" ||
    rawSafe.url.username ||
    rawSafe.url.password ||
    !hasSafePhotonOriginIfWrapped(rawSafe.url)
  ) {
    return null;
  }
  const normalized = normalizeCoverImageUrl(trimmed);
  if (!normalized || normalized.length > MAX_PROOF_COVER_URL_LENGTH) return null;
  if (isLowResOrRejectedCoverUrl(normalized, null, null)) return null;
  const safe = validateSafePublicHttpUrl(normalized);
  if (!safe.ok) return null;
  const parsed = safe.url;
  if (
    parsed.protocol !== "https:" ||
    parsed.username ||
    parsed.password ||
    !hasSafePhotonOriginIfWrapped(parsed)
  ) {
    return null;
  }
  return parsed.href;
}

export function validProofPublishedAt(raw: string | null | undefined): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > MAX_PROOF_PUBLISHED_AT_LENGTH || !ISO_DATE_PREFIX_RE.test(trimmed)) {
    return null;
  }
  const parsed = Date.parse(trimmed);
  if (!Number.isFinite(parsed)) return null;
  const year = new Date(parsed).getUTCFullYear();
  if (year < 1970 || parsed > Date.now() + 86_400_000) return null;
  return new Date(parsed).toISOString();
}

export function readingProofMetadata(article: WebExtractResponse, verifiedAt?: string): Record<string, string> {
  const metadata: Record<string, string> = {
    words: String(article.quality_signals?.word_count ?? 0),
  };
  if (verifiedAt) metadata.verified_at = verifiedAt;
  const heroImageUrl = validProofCoverUrl(article.hero_image_url);
  if (heroImageUrl) metadata.hero_image_url = heroImageUrl;
  const publishedAt = validProofPublishedAt(article.published_at);
  if (publishedAt) metadata.published_at = publishedAt;
  return metadata;
}

export type ReadingInspection = { reason: string; article?: WebExtractResponse; expectedWords?: number };

// HTML5 allows omitting </html>; scripts or comments may follow </body>.
// Reject a capped response even if it contains a closing tag.
function completeHtml(html: string) {
  return new TextEncoder().encode(html).length < 2_000_000 && /<\/(?:body|html)>/i.test(html);
}

const BOT_CHALLENGE_TITLE_RE =
  /(access\s+(to\s+this\s+page\s+has\s+been\s+)?denied|just\s+a\s+moment|attention\s+required|are\s+you\s+a\s+robot|robot\s+or\s+human|please\s+enable\s+js|verify\s+you\s+are\s+human)/i;
const BOT_CHALLENGE_HTML_MARKER_RE = /\/cdn-cgi\/challenge-platform\/|cf-turnstile|window\._cf_chl_opt/i;
const BOT_CHALLENGE_PHRASES = [
  "are you a robot",
  "unusual activity from your computer network",
  "let us know you're not a robot",
  "let us know you’re not a robot",
  "verify you are human",
  "robot or human",
  "browser supports javascript and cookies",
  "enable javascript and cookies",
  "checking your browser before accessing",
  "access to this page has been denied",
];

function normalizeText(text: string): string {
  return text.toLowerCase().replace(/\s+/g, " ").trim();
}

function isBotChallengeShell(rawHtml: string, title: string, visibleText: string): boolean {
  const normalizedTitle = normalizeText(title);
  if (normalizedTitle && BOT_CHALLENGE_TITLE_RE.test(normalizedTitle)) return true;
  if (visibleText.length < 2000 && BOT_CHALLENGE_HTML_MARKER_RE.test(rawHtml)) return true;
  if (!visibleText) return false;
  let hits = 0;
  for (const phrase of BOT_CHALLENGE_PHRASES) {
    if (visibleText.includes(phrase)) hits += 1;
  }
  return hits >= 2;
}

function isBotChallengeErrorHtml(rawHtml: string): boolean {
  if (!rawHtml) return false;
  const titleMatch = /<title[^>]*>([\s\S]*?)<\/title>/i.exec(rawHtml);
  const title = titleMatch?.[1] || "";
  if (BOT_CHALLENGE_TITLE_RE.test(normalizeText(title))) return true;
  if (BOT_CHALLENGE_HTML_MARKER_RE.test(rawHtml)) return true;
  const stripped = normalizeText(
    rawHtml
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, " ")
      .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, " ")
      .replace(/<[^>]+>/g, " ")
  );
  let hits = 0;
  for (const phrase of BOT_CHALLENGE_PHRASES) {
    if (stripped.includes(phrase)) hits += 1;
  }
  return hits >= 2;
}

const ARTICLE_JSONLD_TYPE_RE = /^(?:https?:\/\/schema\.org\/)?(?:[a-z]*Article|BlogPosting|WebPage|CreativeWork)$/i;
const NON_PRIMARY_JSONLD_TYPE_RE =
  /^(?:https?:\/\/schema\.org\/)?(?:WebPageElement|VideoObject|AudioObject|ImageObject|Organization|Person|BreadcrumbList|SiteNavigationElement|SearchAction)$/i;
const LOGIN_TITLE_RE = /^(?:sign in|log in|login|subscribe)(?:\s|$)/i;
const PAID_ACCESS_RE = /(?:^|[^a-z])(?:premium|subscribers?|metered|paid)(?:$|[^a-z])/i;
const PREVIEW_TEMPLATE_RE = /(?:^|[^a-z])preview(?:$|[^a-z])/i;
const JS_WALL_PHRASE_RE =
  /(?:please enable javascript|enable javascript and cookies|javascript is required|please turn javascript on|browser does not support javascript)/i;

function getMetaValue(doc: Document, names: string[]): string | null {
  for (const name of names) {
    const escaped = name.replace(/"/g, '\\"');
    const els = Array.from(doc.querySelectorAll(`meta[property="${escaped}"], meta[name="${escaped}"]`));
    for (const el of els) {
      if (el.closest("script, style, noscript, template")) continue;
      const content = el.getAttribute("content")?.trim();
      if (content) return content;
    }
  }
  return null;
}

function normalizeUrlForComparison(raw: string, baseUrl: string): string | null {
  try {
    const parsed = new URL(raw.trim(), baseUrl);
    parsed.hash = "";
    return parsed.href.replace(/\/$/, "");
  } catch {
    return null;
  }
}

interface ArticleJsonLdSignals {
  declaredPaid: boolean;
  declaredFree: boolean;
  declaredWordCount: number;
}

// Inspect primary article-level JSON-LD nodes (and untyped root nodes) without
// recursing into `hasPart` sub-elements like `.emailwall` newsletter popups.
function inspectPrimaryArticleJsonLd(doc: Document, pageUrl: string, canonicalUrl: string | null): ArticleJsonLdSignals {
  const allowedUrls = new Set<string>();
  const normalizedPage = normalizeUrlForComparison(pageUrl, pageUrl);
  if (normalizedPage) allowedUrls.add(normalizedPage);
  if (canonicalUrl) {
    const normalizedCanonical = normalizeUrlForComparison(canonicalUrl, pageUrl);
    if (normalizedCanonical) allowedUrls.add(normalizedCanonical);
  }

  let declaredPaid = false;
  let declaredFree = false;
  let declaredWordCount = 0;

  const visited = new Set<object>();
  const pagePath = (() => {
    try { return new URL(pageUrl).pathname.replace(/\/$/, ""); } catch { return ""; }
  })();
  const pageHost = canonicalPublisherHost(pageUrl);

  const nodeUrlMatches = (obj: Record<string, unknown>): boolean => {
    const pageRef = obj.mainEntityOfPage;
    const pageId = pageRef && typeof pageRef === "object" ? (pageRef as Record<string, unknown>)["@id"] : pageRef;
    const urlLinks = [obj.url, pageId, obj["@id"]].filter(
      (value): value is string => typeof value === "string" && value.trim().length > 0
    );
    if (urlLinks.length === 0) return true;
    return urlLinks.some((link) => {
      const normalized = normalizeUrlForComparison(link, pageUrl);
      if (!normalized) return false;
      if (allowedUrls.has(normalized)) return true;
      try {
        const parsedLink = new URL(normalized);
        return canonicalPublisherHost(parsedLink.hostname) === pageHost &&
          parsedLink.pathname.replace(/\/$/, "") === pagePath;
      } catch {
        return false;
      }
    });
  };

  const visitPrimaryNode = (node: unknown, depth = 0): void => {
    if (!node || depth > 8) return;
    if (Array.isArray(node)) {
      for (const item of node) visitPrimaryNode(item, depth + 1);
      return;
    }
    if (typeof node !== "object") return;
    if (visited.has(node)) return;
    visited.add(node);
    const obj = node as Record<string, unknown>;
    if (obj["@graph"]) {
      visitPrimaryNode(obj["@graph"], depth + 1);
    }

    const matchesCurrentPage = nodeUrlMatches(obj);
    if (matchesCurrentPage) {
      if (obj.mainEntity && typeof obj.mainEntity === "object") {
        visitPrimaryNode(obj.mainEntity, depth + 1);
      }
      if (obj.mainEntityOfPage && typeof obj.mainEntityOfPage === "object") {
        visitPrimaryNode(obj.mainEntityOfPage, depth + 1);
      }
    }

    const rawTypes = obj["@type"] == null ? [] : (Array.isArray(obj["@type"]) ? obj["@type"] : [obj["@type"]]);
    const types = rawTypes.filter((value): value is string => typeof value === "string");
    if (types.length > 0) {
      if (types.every((t) => NON_PRIMARY_JSONLD_TYPE_RE.test(t.trim()))) return;
      if (!types.some((t) => ARTICLE_JSONLD_TYPE_RE.test(t.trim()))) return;
    } else if (obj.isAccessibleForFree === undefined && obj.wordCount === undefined) {
      return;
    }

    if (!matchesCurrentPage) return;

    if (obj.wordCount !== undefined && obj.wordCount !== null) {
      const parsedCount =
        typeof obj.wordCount === "number"
          ? obj.wordCount
          : typeof obj.wordCount === "string"
            ? Number(obj.wordCount.replace(/,/g, ""))
            : Number.NaN;
      if (Number.isSafeInteger(parsedCount) && parsedCount > 0) {
        declaredWordCount = Math.max(declaredWordCount, parsedCount);
      }
    }

    const flag = obj.isAccessibleForFree;
    if (typeof flag === "boolean") {
      if (flag === false) declaredPaid = true;
      else declaredFree = true;
    } else if (typeof flag === "string") {
      const label = flag.trim().toLowerCase();
      if (label === "false") declaredPaid = true;
      else if (label === "true") declaredFree = true;
    }
  };

  for (const script of Array.from(doc.querySelectorAll('script[type="application/ld+json"]'))) {
    const raw = (script.textContent || "").trim();
    if (!raw) continue;
    try {
      visitPrimaryNode(JSON.parse(raw) as unknown);
    } catch {
      // Ignore malformed JSON-LD blocks
    }
  }

  return { declaredPaid, declaredFree, declaredWordCount };
}

function retainedCaptionWordCount(
  article: WebExtractResponse,
  figures: ReturnType<typeof extractFigureCaptionsFromDom>,
): number {
  if (!figures.size || !Array.isArray(article.blocks)) return 0;
  const clean = (value: string) => value.replace(/\s+/g, " ").trim();
  const seen = new Set(
    article.blocks
      .filter((b) => b.block_type !== "image" && b.block_type !== "cover")
      .map((b) => clean(b.plain_text || "").toLowerCase())
  );
  const captions: Array<{ block_type: string; plain_text: string }> = [];
  for (const block of article.blocks) {
    if (block.block_type !== "image" || !block.media_ref || !block.plain_text) continue;
    const original = figures.get(block.media_ref)?.caption;
    const text = clean(block.plain_text);
    if (!original || !text || text !== clean(original) || seen.has(text.toLowerCase())) continue;
    seen.add(text.toLowerCase());
    captions.push({ block_type: "paragraph", plain_text: text });
  }
  return countEffectiveWords(captions);
}

interface ReadingRequest {
  stage: "free" | "recovery" | "confirm";
  sourceDomain?: string;
  feedTrailingSlash?: boolean;
  // A redirect is a new outbound request, not inherited permission.
  beforeRedirect?: () => Promise<boolean>;
}

async function fetchReviewedPage(url: string, env: DiscoverEnv, audit: boolean, options?: ReadingRequest) {
  const sourceDomain = options?.sourceDomain;
  const firstParty = sourceDomain && firstPartyArticle(url, sourceDomain) ? sourceDomain : undefined;
  if (!firstParty && !reviewedArticle(url) && !(audit && diagnosticUrl(url))) return { reason: "unreviewed_path" };
  if (isReadingPolicyBlocked(url, env)) return { reason: "policy" };
  const request = (target: string, userAgent: string) => fetch(target, {
    redirect: "manual", credentials: "omit", signal: AbortSignal.timeout(10000),
    headers: {
      Accept: STANDARD_ACCEPT_HEADER,
      "Accept-Language": "en-US,en;q=0.9",
      "User-Agent": userAgent,
    },
  });
  let userAgent = READERPOD_USER_AGENT;
  let retriedWithBrowserUa = false;
  const retryWithBrowserUaIfNeeded = async (target: string, response: Response): Promise<Response> => {
    if ((response.status === 520 || response.status === 403) && !retriedWithBrowserUa) {
      retriedWithBrowserUa = true;
      await response.body?.cancel().catch(() => {});
      userAgent = BROWSER_USER_AGENT;
      return request(target, userAgent);
    }
    return response;
  };
  const initial = new URL(publisherAddress(url, !!firstParty && options?.feedTrailingSlash));
  let current = initial;
  let res = await request(current.href, userAgent);
  res = await retryWithBrowserUaIfNeeded(current.href, res);
  // A change of host is only a free reading opportunity. Payment and
  // confirmation remain bound to the publisher on the original catalog item.
  for (let hop = 0; hop < 2 && res.status >= 300 && res.status < 400; hop++) {
    const next = articleRedirect(initial, current, res.status, res.headers.get("location"),
      options?.stage === "free" ? firstParty : undefined);
    if (!next || isReadingPolicyBlocked(next.href, env)) break;
    await res.body?.cancel().catch(() => {});
    if (options?.beforeRedirect && !(await options.beforeRedirect())) return { reason: "eligibility_changed" };
    current = next;
    res = await request(current.href, userAgent);
    res = await retryWithBrowserUaIfNeeded(current.href, res);
  }
  if (res.status !== 200) {
    if (res.status === 403 || res.status === 520) {
      if (res.headers.get("cf-mitigated")?.toLowerCase() === "challenge") {
        await res.body?.cancel().catch(() => {});
        return { reason: "bot_challenge" };
      }
      if (/^text\/html\b/i.test(res.headers.get("content-type") || "")) {
        const snippet = await readBoundedHtml(res, 65_536, 3000).catch(() => "");
        if (isBotChallengeErrorHtml(snippet)) return { reason: "bot_challenge" };
      } else {
        await res.body?.cancel().catch(() => {});
      }
      return { reason: "http_" + res.status };
    }
    await res.body?.cancel().catch(() => {});
    return { reason: "http_" + res.status };
  }
  if (!/^text\/html\b/i.test(res.headers.get("content-type") || "")) {
    await res.body?.cancel().catch(() => {});
    return { reason: "not_html" };
  }
  const html = await readBoundedHtml(res, 2_000_000, 8000);
  return { html, address: current.href, movedHost: current.hostname !== initial.hostname };
}

async function inspectArticle(url: string, env: DiscoverEnv, audit: boolean): Promise<ReadingInspection> {
  const page = await fetchReviewedPage(url, env, audit);
  if (page.html === undefined) return { reason: page.reason };
  const inspected = await inspectPublicHtml(page.address, page.html, false);
  if (inspected.article) {
    return { ...inspected, article: { ...inspected.article, canonical_url: url } };
  }
  return inspected;
}

export type RecoveryOrigin =
  | { reason: "stop"; detail: string }
  | { reason: "public_full"; article: WebExtractResponse }
  | { reason: "shortfall"; expectedWords: number }
  | { reason: Exclude<RecoverableOriginReason, "shortfall">; expectedWords?: number };

// Preserve distinct origin outcomes so non-recoverable paywalls/dead links/briefs
// never spend Firecrawl credits while WAF/bot/JS/shortfall failures can recover.
export async function inspectRecoveryOrigin(url: string, env: DiscoverEnv, options: ReadingRequest): Promise<RecoveryOrigin> {
  try {
    const page = await fetchReviewedPage(url, env, false, options);
    if (page.html === undefined) {
      const reason = page.reason || "transient";
      if (isRecoverableOriginReason(reason) && reason !== "shortfall") {
        return { reason };
      }
      return { reason: "stop", detail: reason };
    }
    if (!completeHtml(page.html)) return { reason: "incomplete_html" };
    // Resolve canonical declarations and relative assets at the actual
    // document, then bind the verified result to the unchanged catalog key.
    const inspected = await inspectPublicHtml(page.address, page.html, false);
    if (inspected.article) {
      return { reason: "public_full", article: { ...inspected.article, canonical_url: url } };
    }
    if (inspected.reason === "shortfall") {
      return { reason: "shortfall", expectedWords: inspected.expectedWords ?? 0 };
    }
    if (isRecoverableOriginReason(inspected.reason) && inspected.reason !== "shortfall") {
      return { reason: inspected.reason };
    }
    return { reason: "stop", detail: inspected.reason || "incomplete_article" };
  } catch {
    return { reason: "transient" };
  }
}

export async function inspectPublicHtml(url: string, html: string, requireFreeDeclaration = false): Promise<ReadingInspection> {
  if (!completeHtml(html)) return { reason: "incomplete_html" };

  const { document: doc } = parseHTML(html);
  const rawCanonical =
    doc.querySelector('link[rel="canonical"]')?.getAttribute("href") ||
    getMetaValue(doc, ["og:url", "twitter:url"]);
  let resolvedCanonical: string | null = null;
  if (rawCanonical && rawCanonical.trim()) {
    try {
      const parsedCanonical = new URL(rawCanonical.trim(), url);
      parsedCanonical.hash = "";
      resolvedCanonical = parsedCanonical.href;
    } catch {
      return { reason: "access_denied" };
    }
    if (!isSamePublisherArticleUrl(resolvedCanonical, url)) {
      return { reason: "access_denied" };
    }
  }

  const jsonLd = inspectPrimaryArticleJsonLd(doc, url, resolvedCanonical);
  if (jsonLd.declaredPaid) return { reason: "declared_paid" };
  const hasMicrodataPaid = Array.from(doc.querySelectorAll("[itemprop][content]")).some(
    (el) =>
      (el.getAttribute("itemprop") || "").trim().toLowerCase() === "isaccessibleforfree" &&
      (el.getAttribute("content") || "").trim().toLowerCase() === "false" &&
      !el.closest('script, style, noscript, template, [itemprop="hasPart" i], .emailwall')
  );
  if (hasMicrodataPaid) {
    return { reason: "declared_paid" };
  }

  const articleAccess = getMetaValue(doc, ["article.access", "article:access", "lp.article:access"])?.toLowerCase() ?? null;
  const articleContentTier = getMetaValue(doc, ["article:content_tier", "article.content_tier"])?.toLowerCase() ?? null;
  const articleTemplate = getMetaValue(doc, ["article.template", "article:template"])?.toLowerCase() ?? null;
  if (articleAccess && !["free", "public", "open"].includes(articleAccess)) {
    return { reason: PAID_ACCESS_RE.test(articleAccess) ? "declared_paid" : "paywall_preview" };
  }
  if (articleContentTier && /(?:^|[^a-z])(?:locked|premium|subscribers?|metered|paid)(?:$|[^a-z])/i.test(articleContentTier)) {
    return { reason: "declared_paid" };
  }
  if (articleTemplate) {
    if (PAID_ACCESS_RE.test(articleTemplate)) return { reason: "declared_paid" };
    if (PREVIEW_TEMPLATE_RE.test(articleTemplate)) return { reason: "paywall_preview" };
  }

  if (requireFreeDeclaration && !jsonLd.declaredFree) {
    return { reason: "no_free_declaration" };
  }

  const origFigureCaptions = extractFigureCaptionsFromDom(doc, url);
  const docTitle = doc.title?.trim() || "";
  const h1Text = doc.querySelector("h1")?.textContent?.trim() || "";
  const scriptCount = doc.querySelectorAll("script").length;
  const hasSpaRoot = Boolean(doc.querySelector('#__next, #root, #app, [data-reactroot], script#__NEXT_DATA__'));
  const hasDomPaywallMarker = Array.from(doc.querySelectorAll(PUBLIC_PAYWALL_BANNER_SELECTOR)).some(
    (el) => !el.closest('script, style, noscript, template, [hidden], [aria-hidden="true"]')
  );
  const passwordInputs = Array.from(doc.querySelectorAll('form input[type="password"]'));
  const hasArticlePasswordForm = passwordInputs.some(
    (input) =>
      Boolean(input.closest("article, main")) &&
      !input.closest('header, nav, footer, script, style, noscript, template, [hidden], [aria-hidden="true"]')
  );
  const hasVisiblePasswordForm = passwordInputs.some(
    (input) => !input.closest('script, style, noscript, template, [hidden], [aria-hidden="true"]')
  );

  if (doc.body) {
    for (const hiddenEl of Array.from(doc.body.querySelectorAll('script, style, noscript, template, [hidden], [aria-hidden="true"]'))) {
      hiddenEl.remove();
    }
  }
  const visibleBodyText = normalizeText(doc.body?.textContent || "");

  if (isBotChallengeShell(html, docTitle, visibleBodyText)) {
    return { reason: "bot_challenge" };
  }
  if (
    hasDomPaywallMarker ||
    LOGIN_TITLE_RE.test(docTitle) ||
    LOGIN_TITLE_RE.test(h1Text) ||
    hasArticlePasswordForm ||
    PUBLIC_PAYWALL_PHRASE_RE.test(visibleBodyText)
  ) {
    return { reason: "paywall_preview" };
  }

  const result = await extractArticleFromHtml(html, url, false);
  if (result.access_state === "paywall_preview") return { reason: "paywall_preview" };
  if (result.access_state === "fetch_failed") {
    if (result.fallback_reason === "bot_challenge_shell") return { reason: "bot_challenge" };
    if (result.fallback_reason === "redirect_or_interstitial_shell") return { reason: "js_shell" };
    return { reason: "incomplete_article" };
  }
  if (result.access_state === "partial_extraction") return { reason: "js_shell" };

  const words = result.quality_signals?.word_count ?? 0;
  if (hasVisiblePasswordForm && words < 200) {
    return { reason: "paywall_preview" };
  }

  const extractedCanonical = result.canonical_url || url;
  if (!isSamePublisherArticleUrl(extractedCanonical, url)) {
    return { reason: "access_denied" };
  }

  if (jsonLd.declaredWordCount > 0 && words >= 200) {
    const minimum = words >= 500 ? jsonLd.declaredWordCount * 0.75 : jsonLd.declaredWordCount * 0.85;
    if (words < minimum && words + retainedCaptionWordCount(result, origFigureCaptions) < minimum) {
      return { reason: "shortfall", expectedWords: jsonLd.declaredWordCount };
    }
  }

  const article = { ...result, canonical_url: url };
  if (validPublicText(article, url)) {
    return { reason: "public_full", article };
  }

  const looksLikeJsShell =
    (words < 120 && JS_WALL_PHRASE_RE.test(visibleBodyText)) ||
    (words < 80 && html.length > 20_000 && scriptCount >= 3) ||
    (words < 30 && scriptCount >= 3 && hasSpaRoot);
  if (looksLikeJsShell) return { reason: "js_shell" };
  if (words > 0) return { reason: "short_article" };
  return { reason: scriptCount >= 2 ? "js_shell" : "incomplete_article" };
}

export async function readPublicArticle(url: string, env: DiscoverEnv) {
  return (await inspectArticle(url, env, false)).article ?? null;
}

export async function runReadingJob(env: DiscoverEnv, job: ReadingJob) {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !env.IMPORT_QUEUE) throw new Error("reading_bindings_missing");
  // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
  if (!job.audit && env.DISCOVER_AUTOMATIC_READING === "true") return;
  const settled = await storedArticleDigests(bucket);
  if (job.audit) {
    if (job.urls?.length !== 1) throw new Error("one_audit_url_required");
    const url = job.urls[0];
    if (settled.has(readingDigest(url)) || await bucket.get(readingKey(url))) return;
    const result = await inspectArticle(url, env, true).catch((error: Error) => ({
      reason: ["restricted_article", "incomplete_article", "body_timeout"].includes(error.message)
        ? error.message : error.name === "TimeoutError" ? "timeout" : "fetch_or_parse_failed",
      article: undefined,
    }));
    // Outcome and URL digest only. No article body, user data or query parameters.
    await bucket.put("discover/reading-audit/v1/" + result.reason + "/" + readingKey(url).slice(READING_PREFIX.length),
      JSON.stringify({ checked_at: new Date().toISOString(), words: result.article?.quality_signals?.word_count ?? 0 }));
    return;
  }
  if (!job.urls) {
    const catalog = await (await bucket.get(DISCOVER_CATALOG_R2_KEY))?.json<DiscoverCatalogSnapshot>();
    if (!catalog) throw new Error("reading_catalog_missing");
    const urls = [...new Set(catalog.items.filter(reviewedReadingItem).map(i => i.canonical_url))]
      .filter(url => !settled.has(readingDigest(url)));
    for (let i = 0; i < urls.length; i += 100) {
      await env.IMPORT_QUEUE.sendBatch(urls.slice(i, i + 100).map((url, j) => ({
        body: { kind: "discover_reading", urls: [url] }, delaySeconds: Math.min(900, (i + j) * 2),
      })));
    }
    console.log("discover_reading_queued", urls.length);
    return;
  }
  for (const url of job.urls) {
    if (!reviewedArticle(url) || settled.has(readingDigest(url))) continue;
    const key = readingKey(url);
    const existing = await bucket.get(key);
    if (existing && validPublicText(await existing.json<WebExtractResponse>().catch(() => null), url)) continue;
    const article = await readPublicArticle(url, env).catch(() => null);
    if (article) await bucket.put(key, JSON.stringify(article), {
      httpMetadata: { contentType: "application/json" },
      customMetadata: readingProofMetadata(article),
      onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
    });
    console.log("discover_reading_result", new URL(url).hostname, article?.quality_signals?.word_count ?? 0);
  }
}
