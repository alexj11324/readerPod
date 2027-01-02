import { discoverOwnerPaywallHeld, discoverOwnerPaywallUrl } from "./discover-owner-paywall";
import { readingKey, readingDigest, reviewedArticle, publicArticleUrl, firstPartyArticle, matchesReadingBody, validPublicText, publishedReading, usesPublishedReadingCatalog } from "./public-reading";
import { hasSameArticlePathContinuity } from "./article-address";
import { publisherHost } from "./rss-only";
import { canonicalizeUrl } from "./article-identity";
import "./dom-parser-shim";
import { Readability } from "@mozilla/readability";
import Defuddle from "defuddle/full";
import { parseHTML } from "linkedom/worker";
import { capturePostHogEvent, shouldRevalidateIncompleteAuthorRecord, type PostHogEnv } from "./authors";
import {
  computeCompositeAuthorId,
  enqueueAuthorEnrichJob,
  isSharedHostingApexHost,
  lookupAuthorRegistry,
  normalizeRegistryDomain,
  resolvePublicAvatarUrl,
} from "./author-registry";
import {
  firecrawlFetchJson,
  resolveFirecrawlTransport,
  type FirecrawlEnv,
} from "./author-firecrawl";
import {
  runApifyWebsiteCrawler,
  type ApifyEnv,
} from "./apify";
import { classifyArticleTopics, type ClassifyEnv } from "./classify";
import {
  convertLegacyBlocksToMarkdown,
  extractFigureCaptionsFromDom,
  figureRenditionKey,
  htmlToCanonicalMarkdown,
  isDirectMarkdownResponse,
  joinMarkdownFragments,
  normalizeImageLookupKey,
  sanitizeLinkHref,
  MARKDOWN_V1_CONTENT_FORMAT,
  MARKDOWN_V1_DIALECT,
  MARKDOWN_V1_OFFSET_ENCODING,
  MARKDOWN_V1_SCHEMA_VERSION,
  parseMarkdownToCanonicalDocument,
  sha256HexSync,
  stripHtmlCommentsSafely,
  type FigureCaptionEntry,
  type MarkdownBlockType,
  type MarkdownRichSpan,
  type MarkdownSidecar,
  type MarkdownSidecarBlock,
} from "./markdown-content";
import {
  normalizePublisherDomain,
  seedOrEnqueuePublisherBrandFromExtract,
} from "./publisher-brand";
import {
  admitEdgeExtractionFallback,
  reconcileEdgeAdmission,
  type CostGuardEnv,
} from "./cost-budget-guard";
import { isPrivateVisibilityZone, scheduleR2Write, sha256Hex } from "./r2-cache";
import {
  isPrivateOrBlockedHost,
  resolveCanonicalUrl,
  URL_RESOLVER_MAX_HTML_BYTES,
  validateSafePublicHttpUrl,
  type UrlResolutionResult,
  type WrapperMetadata,
} from "./url-resolver";

const EXTRACT_R2_CACHE_TTL_MS = 24 * 60 * 60 * 1000;

function canonicalizeUrlForExtractCache(rawUrl: string): string {
  try {
    const u = new URL(rawUrl);
    u.hash = "";
    return u.toString();
  } catch {
    return rawUrl.trim();
  }
}

export type ExtractorProvider =
  | "dom_defuddle"
  | "dom_readability"
  | "direct_markdown"
  | "fxtwitter"
  | "firecrawl_local"
  | "cf_browser_run"
  | "exa_contents"
  | "firecrawl"
  | "apify_crawler"
  | "paywall_allowlist_policy";

export interface ExtractEnv extends PostHogEnv, ApifyEnv, ClassifyEnv, CostGuardEnv, FirecrawlEnv {
  DISCOVER_PUBLIC_READING?: string;
  DISCOVER_AUTOMATIC_READING?: string;
  DISCOVER_READ_ONLY_PUBLICATION?: string;
  IMPORT_QUEUE?: Queue<unknown>;
  PUBLIC_API_ORIGIN?: string;
  PUBLISHER_BRAND_FIRECRAWL_ENABLED?: string;
  CF_AIG_FIRECRAWL_PROVIDER?: string;
  EXA_API_KEY?: string;
  FIRECRAWL_API_KEY?: string;
  FIRECRAWL_LOCAL_URL?: string;
  FIRECRAWL_LOCAL_TOKEN?: string;
  CF_BROWSER_RUN_URL?: string;
  CF_BROWSER_RUN_TOKEN?: string;
  ALLOW_PAID_EXTRACTION_FALLBACK?: string;
  EXTRACTION_DOMAIN_BLOCKLIST?: string;
  EXTRACTION_BLOCKLIST_EXTRA?: string;
  PAYWALL_ALLOWLIST_DOMAINS?: string;
}

// Legacy domain-level paywall denylist retired per AGENTS.md §2 & ADR-0301:
// Discover editorial exclusions are owned solely by `discover_owner_paywall.json`;
// extraction safety uses `EXTRACTION_DOMAIN_BLOCKLIST` and per-article factual paywall detection.
export const KNOWN_PAYWALLED_DOMAINS: readonly string[] = [];

export const DEFAULT_PAYWALL_ALLOWLIST_DOMAINS: readonly string[] = [];

// Explicit admin blocklist is empty by default; domains are blocklisted only via env overrides.
export const EXTRACTION_BLOCKLIST_DOMAINS: readonly string[] = [];

const PUBLISHER_DISPLAY_NAMES: Record<string, string> = {
  "wsj.com": "The Wall Street Journal",
  "washingtonpost.com": "The Washington Post",
  "ft.com": "Financial Times",
  "economist.com": "The Economist",
  "bloomberg.com": "Bloomberg",
  "barrons.com": "Barron's",
  "theathletic.com": "The Athletic",
  "theinformation.com": "The Information",
  "newyorker.com": "The New Yorker",
  "theatlantic.com": "The Atlantic",
  "wired.com": "WIRED",
  "hbr.org": "Harvard Business Review",
  "stratechery.com": "Stratechery",
  "nytimes.com": "The New York Times",
  "scmp.com": "South China Morning Post",
  "nikkei.com": "Nikkei Asia",
  "caixin.com": "Caixin",
};

export type PaywallPolicyDecisionKind =
  | "blocklisted"
  | "paywall_handoff"
  | "allowlisted_paywall"
  | "open";

export type PaywallPolicyLabel =
  | "domain_blocklisted"
  | "allowlist_handoff"
  | "allowlisted"
  | "open_web";

export interface PaywallPolicyEvaluation {
  decision: PaywallPolicyDecisionKind;
  domain: string;
  isKnownPaywalled: boolean;
  isPaywallAllowlisted: boolean;
  isBlocklisted: boolean;
  paywallPolicy: PaywallPolicyLabel;
  matchedPublisherDomain: string | null;
}

function extractNormalizedHostname(domainOrUrl: string): string {
  const trimmed = domainOrUrl.trim().toLowerCase();
  if (!trimmed) return "";
  try {
    const parsed = trimmed.includes("://") ? new URL(trimmed) : new URL(`https://${trimmed}`);
    return parsed.hostname.toLowerCase().replace(/\.+$/, "");
  } catch {
    return trimmed.replace(/^https?:\/\//, "").split(/[/?#]/)[0].replace(/\.+$/, "");
  }
}

function parseCsvDomains(rawCsv?: string): string[] {
  if (!rawCsv) return [];
  const domains = new Set<string>();
  for (const part of rawCsv.split(",")) {
    const normalized = extractNormalizedHostname(part).replace(/^www\./, "");
    if (normalized) {
      domains.add(normalized);
    }
  }
  return Array.from(domains);
}

function matchDomainList(host: string, domainList: readonly string[]): string | null {
  if (!host) return null;
  for (const domain of domainList) {
    if (host === domain || host.endsWith(`.${domain}`)) {
      return domain;
    }
  }
  return null;
}

export function getEffectiveBlocklistDomains(blocklistCsv?: string, extraCsv?: string): string[] {
  const domains = new Set<string>(EXTRACTION_BLOCKLIST_DOMAINS);
  for (const d of parseCsvDomains(blocklistCsv)) domains.add(d);
  for (const d of parseCsvDomains(extraCsv)) domains.add(d);
  return Array.from(domains);
}

export function getEffectivePaywallAllowlistDomains(allowlistCsv?: string): string[] {
  if (allowlistCsv === undefined) {
    return [...DEFAULT_PAYWALL_ALLOWLIST_DOMAINS];
  }
  return parseCsvDomains(allowlistCsv);
}

/**
 * Matches apex domain AND any subdomain (e.g. `wsj.com`, `www.wsj.com`, `cn.wsj.com`).
 * Accepts either a bare hostname or a full URL.
 */
export function isBlocklistedDomain(
  domainOrUrl: string,
  blocklistCsv?: string,
  extraCsv?: string
): boolean {
  const host = extractNormalizedHostname(domainOrUrl);
  if (!host) return false;
  return matchDomainList(host, getEffectiveBlocklistDomains(blocklistCsv, extraCsv)) !== null;
}

export function isKnownPaywalledDomain(domainOrUrl: string): boolean {
  const host = extractNormalizedHostname(domainOrUrl);
  return matchDomainList(host, KNOWN_PAYWALLED_DOMAINS) !== null;
}

export function isPaywallAllowlistedDomain(domainOrUrl: string, allowlistCsv?: string): boolean {
  const host = extractNormalizedHostname(domainOrUrl);
  return matchDomainList(host, getEffectivePaywallAllowlistDomains(allowlistCsv)) !== null;
}

export function evaluatePaywallPolicy(
  domainOrUrl: string,
  env?: ExtractEnv
): PaywallPolicyEvaluation {
  const host = extractNormalizedHostname(domainOrUrl);
  const matchedPaywall = matchDomainList(host, KNOWN_PAYWALLED_DOMAINS);
  const isKnownPaywalled = matchedPaywall !== null;

  const blocklist = getEffectiveBlocklistDomains(
    env?.EXTRACTION_DOMAIN_BLOCKLIST,
    env?.EXTRACTION_BLOCKLIST_EXTRA
  );
  const matchedBlock = matchDomainList(host, blocklist);
  if (matchedBlock !== null) {
    return {
      decision: "blocklisted",
      domain: host,
      isKnownPaywalled,
      isPaywallAllowlisted: false,
      isBlocklisted: true,
      paywallPolicy: "domain_blocklisted",
      matchedPublisherDomain: matchedBlock,
    };
  }

  if (isKnownPaywalled) {
    const allowlist = getEffectivePaywallAllowlistDomains(env?.PAYWALL_ALLOWLIST_DOMAINS);
    if (matchDomainList(host, allowlist) !== null) {
      return {
        decision: "allowlisted_paywall",
        domain: host,
        isKnownPaywalled: true,
        isPaywallAllowlisted: true,
        isBlocklisted: false,
        paywallPolicy: "allowlisted",
        matchedPublisherDomain: matchedPaywall,
      };
    }
    return {
      decision: "paywall_handoff",
      domain: host,
      isKnownPaywalled: true,
      isPaywallAllowlisted: false,
      isBlocklisted: false,
      paywallPolicy: "allowlist_handoff",
      matchedPublisherDomain: matchedPaywall,
    };
  }

  return {
    decision: "open",
    domain: host,
    isKnownPaywalled: false,
    isPaywallAllowlisted: false,
    isBlocklisted: false,
    paywallPolicy: "open_web",
    matchedPublisherDomain: null,
  };
}

export type OriginCoverKind = "editorial_image" | "publisher_logo" | "author_portrait" | "generic_site_image";

export interface OriginCoverCandidate {
  url: string;
  width: number | null;
  height: number | null;
  kind: OriginCoverKind;
  source: "open_graph" | "twitter_card" | "json_ld" | "defuddle" | "unknown";
  evidence: string[];
}

export interface OriginMetadata {
  extraction_scope: "metadata_only";
  extraction_status: "ok" | "partial" | "failed";
  canonical_url: string;
  original_url?: string | null;
  title: string;
  authors: string[];
  publisher: string | null;
  description: string | null;
  published_at: string | null;
  language: string | null;
  cover: OriginCoverCandidate | null;
  access_state: "metadata_only" | "access_restricted" | "transient_error";
  failure_reason: string | null;
  evidence: string[];
  metadata_provider: "defuddle" | "dom_metadata" | "none";
}

function splitOriginAuthors(raw: string | null | undefined): string[] {
  if (!raw) return [];
  return raw
    .split(/[;,]|(?:\s+and\s+)/i)
    .map((part) => cleanTextWhitespace(part.replace(/^by\s+/i, "")))
    .filter((part) => Boolean(part) && !/^https?:\/\//i.test(part))
    .slice(0, 8);
}

export interface NearH1AuthorCandidate {
  name: string;
  profileUrl: string;
}

export interface PublicationAuthorContext {
  siteName?: string | null;
  publisherName?: string | null;
}

const AUTHOR_PROFILE_PATH_RE =
  /(?:^|\/)(?:author|authors|writer|writers|contributor|contributors|people|person|profile|columnist|journalist|byline|staff|editor|editors)\/([^/?#]+)/i;

const NON_PROFILE_AUTHOR_SEGMENTS = new Set([
  "page",
  "paged",
  "all",
  "index",
  "index.html",
  "index.htm",
  "index.php",
  "list",
  "lists",
  "archive",
  "archives",
  "directory",
  "search",
  "feed",
  "rss",
  "rss.xml",
  "atom",
  "atom.xml",
  "tag",
  "tags",
  "category",
  "categories",
  "topic",
  "topics",
  "letter",
  "a-z",
  "about",
  "contact",
  "subscribe",
  "login",
  "signin",
  "signup",
  "register",
  "share",
  "comments",
]);

const AUTHOR_PAGINATION_PATH_RE = /\/(?:page|paged)\/\d+(?:\/|$)/i;
const AUTHOR_FEED_OR_DATA_EXT_RE = /\.(?:xml|rss|atom|json|css|js|png|jpe?g|gif|svg|webp|ico|pdf)$/i;
const SOCIAL_SHARE_PATH_RE =
  /(?:^|\/)(?:sharer(?:\.php)?|share(?:\.php)?|intent\/(?:tweet|post|like|follow|retweet)|pin\/create|submit)(?:\/|$)/i;
const AUTHOR_PAGINATION_QUERY_KEYS = new Set(["page", "paged", "offset"]);

const SECOND_LEVEL_PUBLIC_SUFFIXES_FOR_AUTHOR_LINK = new Set([
  "ac",
  "co",
  "com",
  "edu",
  "gov",
  "mil",
  "net",
  "nom",
  "org",
  "sch",
]);

const SKIP_ANCHOR_CHILD_TAGS = new Set([
  "svg",
  "style",
  "script",
  "noscript",
  "template",
  "img",
  "picture",
  "time",
  "figure",
]);

const BLOCK_SEPARATOR_TAGS = new Set(["div", "p", "li", "br", "dt", "dd"]);

const EXCLUDED_AUTHOR_TAGS = new Set([
  "nav",
  "footer",
  "aside",
  "form",
  "button",
  "script",
  "style",
  "noscript",
  "template",
  "svg",
  "canvas",
  "figure",
  "figcaption",
  "table",
  "dialog",
]);

const EXCLUDED_AUTHOR_ROLES = new Set([
  "navigation",
  "banner",
  "contentinfo",
  "complementary",
  "dialog",
  "menu",
  "menubar",
  "toolbar",
  "search",
]);

const NEAR_H1_EXCLUDED_REGION_RE =
  /(?:^|[\s_-])(related[-_]?(?:posts?|articles?|stories|links?|content|items?|reading|widget|section|box|list)|recommended[-_]?(?:posts?|articles?|stories|reading|widget|section|list)|more[-_]?(?:stories|articles|from)|read[-_]?next|also[-_]?read|up[-_]?next|further[-_]?reading|trending[-_]?(?:posts?|articles?|stories|now|widget|list)|most[-_]?(?:read|popular|viewed)|comments?[-_](?:section|list|area|box|wrap(?:per)?|container|thread)|disqus|navbar|navigation|site[-_]?nav|main[-_]?nav|top[-_]?nav|sub[-_]?nav|breadcrumbs?|masthead|topbar|site[-_]?(?:header|footer|bar)|page[-_]?(?:header|footer)|footer[-_]?widget|sidebar|promo[-_]?(?:box|card|banner|widget|bar|slot)|ad[-_]?slot|advertisement|sponsor(?:ed)?[-_]?(?:box|card|banner|widget|content|post)?|newsletter[-_](?:signup|box|form|cta|banner|widget|card|promo)|subscribe[-_](?:box|form|banner|cta|widget|card|modal|prompt|wall)|share[-_](?:bar|box|buttons?|links?|tools?|widget|menu)|social[-_](?:share|links?|bar|buttons?|icons?|widget|media|nav|menu)|tags[-_]?list|post[-_]?tags|article[-_]?tags|topic[-_]?tags)(?:$|[\s_-])|(?:^|\s)(?:related|recommended|comments?|respond|nav|share|subscribe)(?:$|\s)/i;

const NEAR_H1_TERMINATING_REGION_RE =
  /(?:^|[\s_-])(related[-_]?(?:posts?|articles?|stories|links?|content|items?|reading|widget|section|box|list)|recommended[-_]?(?:posts?|articles?|stories|reading|widget|section|list)|more[-_]?(?:stories|articles|from)|read[-_]?next|also[-_]?read|up[-_]?next|further[-_]?reading|comments?[-_](?:section|list|area|box|wrap(?:per)?|container|thread)|disqus|site[-_]?footer|page[-_]?footer|footer[-_]?widget)(?:$|[\s_-])|(?:^|\s)(?:related|recommended|comments?|respond)(?:$|\s)/i;

const SITE_BANNER_HEADER_RE =
  /(?:^|[\s_-])(?:(?:site|global|page|main|top)[-_]?(?:header|bar|banner)|masthead|navbar|topbar)(?:$|[\s_-])/i;

const SUBTITLE_P_CLASS_RE =
  /(?:^|[\s_-])(subtitle|subhead|subheading|standfirst|dek|deck|lead|lede|excerpt|abstract|summary|description|intro|kicker)(?:$|[\s_-])/i;

const RELATED_SECTION_HEADING_RE =
  /\b(?:related|recommended|more\s+(?:from|stories|articles|in|on)|read\s+next|also\s+read|up\s+next|trending|popular|latest|comments?|discussion|about\s+the\s+author|newsletter|subscribe|most\s+read|further\s+reading)\b/i;

const AUTHOR_NAV_CTA_EXACT = new Set([
  "read more",
  "more",
  "more from",
  "more by",
  "more articles",
  "more stories",
  "see more",
  "see all",
  "view all",
  "show all",
  "browse all",
  "all authors",
  "all writers",
  "all contributors",
  "all editors",
  "our authors",
  "our writers",
  "our contributors",
  "our staff",
  "our team",
  "meet the team",
  "about",
  "about us",
  "about the author",
  "author",
  "authors",
  "writer",
  "writers",
  "contributor",
  "contributors",
  "columnist",
  "columnists",
  "journalist",
  "journalists",
  "staff",
  "editor",
  "editors",
  "people",
  "profile",
  "view profile",
  "full profile",
  "author profile",
  "author bio",
  "read bio",
  "read full bio",
  "follow",
  "follow us",
  "unfollow",
  "subscribe",
  "subscribe now",
  "sign up",
  "sign in",
  "log in",
  "login",
  "register",
  "join",
  "join us",
  "support",
  "support us",
  "donate",
  "contribute",
  "membership",
  "become a member",
  "comment",
  "comments",
  "leave a comment",
  "reply",
  "share",
  "tweet",
  "email",
  "print",
  "save",
  "bookmark",
  "home",
  "menu",
  "search",
  "next",
  "previous",
  "prev",
  "back",
  "top",
  "skip to content",
  "continue reading",
  "learn more",
  "click here",
  "contact",
  "contact us",
  "newsletter",
  "rss",
  "feed",
  "archive",
  "archives",
  "index",
]);

const AUTHOR_NAV_CTA_PREFIX_RE =
  /^(?:read\s+more|more\s+(?:from|by|on|about|stories|articles|posts)|see\s+(?:all|more)|view\s+(?:all|more|full|profile|bio)|show\s+all|browse\s+all|all\s+(?:authors|writers|contributors|editors|staff|articles|posts|stories)|follow\b|unfollow\b|subscribe\b|support\b|donate\b|share\b|leave\s+a\s+comment|post\s+a\s+comment|sign\s+(?:in|up)|log\s+in|continue\s+reading|click\s+here|learn\s+more|about\s+(?:us|the\s+author)|published\s+(?:on|in|by)|updated\s+(?:on|at)|posted\s+(?:on|in|by))/i;

const AUTHOR_DATE_MONTH_RE =
  /^(?:(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b[\s,.-]*\d{1,2}(?:st|nd|rd|th)?(?:[\s,.-]+\d{2,4})?|\d{1,2}(?:st|nd|rd|th)?[\s,.-]+(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)(?:[\s,.-]+\d{2,4})?|\d{4}[-/.]\d{1,2}[-/.]\d{1,2}(?:[T\s]\d{1,2}:\d{2}(?::\d{2})?.*)?|\d{1,2}[-/.]\d{1,2}[-/.]\d{2,4})$/i;

const AUTHOR_RELATIVE_OR_METRIC_RE =
  /^(?:\d+\s+(?:sec(?:ond)?s?|min(?:ute)?s?|hours?|days?|weeks?|months?|years?)\s+ago|\d+\s+min(?:ute)?s?\s+read|\d+\s+(?:comments?|replies|shares?|likes?|views?|articles?|posts?|stories)|page\s+\d+|issue\s+#?\d+)$/i;

const AUTHOR_URL_OR_DOMAIN_RE =
  /(?:https?:\/\/|mailto:|www\.|[^\s@]+@[^\s@]+\.[^\s@]+|^(?:[a-z0-9-]+\.)+(?:com|org|net|io|co|edu|gov|news|app|dev|eu|uk|de|fr|es|it|nl|ch|at|ca|au|jp|cn|info|biz|me|tv|ai|media|press|online|site|blog|substack|medium)(?:\/.*)?$)/i;

const PUBLICATION_DESK_TOKENS = new Set([
  "editorial",
  "editor",
  "editors",
  "staff",
  "newsroom",
  "desk",
  "team",
  "board",
  "collective",
  "bureau",
  "wire",
  "wires",
  "contributors",
  "correspondents",
  "reporters",
  "writers",
  "journalists",
  "redaktion",
  "redaction",
  "redaccion",
  "redazione",
  "admin",
  "administrator",
  "webmaster",
  "news",
  "magazine",
  "review",
  "journal",
  "press",
  "media",
  "group",
  "office",
]);

const PURE_DESK_ONLY_TOKENS = new Set([
  "editorial",
  "editor",
  "editors",
  "staff",
  "newsroom",
  "desk",
  "team",
  "board",
  "collective",
  "bureau",
  "contributors",
  "correspondents",
  "reporters",
  "writers",
  "journalists",
  "redaktion",
  "redaction",
  "redaccion",
  "redazione",
  "admin",
  "administrator",
  "webmaster",
  "anonymous",
  "unknown",
]);

const PUBLICATION_STOP_TOKENS = new Set([
  "the",
  "of",
  "at",
  "by",
  "for",
  "and",
  "in",
  "on",
  "de",
  "la",
  "le",
  "der",
  "die",
  "das",
]);

function normalizeAuthorMatchText(raw: string): string {
  return raw
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function registrableHostForAuthorLink(host: string): string {
  const clean = normalizeRegistryDomain(host);
  if (!clean || !clean.includes(".")) return clean;
  const labels = clean.split(".").filter(Boolean);
  if (labels.length <= 2) return clean;
  const last = labels[labels.length - 1];
  const secondLast = labels[labels.length - 2];
  if (last.length === 2 && SECOND_LEVEL_PUBLIC_SUFFIXES_FOR_AUTHOR_LINK.has(secondLast)) {
    return labels.slice(-3).join(".");
  }
  return labels.slice(-2).join(".");
}

function isSameSiteAuthorLink(linkUrl: URL, articleUrl: URL): boolean {
  const linkHost = normalizeRegistryDomain(linkUrl.hostname);
  const articleHost = normalizeRegistryDomain(articleUrl.hostname);
  if (!linkHost || !articleHost) return false;
  if (linkHost === articleHost) return true;
  const linkApex = registrableHostForAuthorLink(linkHost);
  const articleApex = registrableHostForAuthorLink(articleHost);
  if (!linkApex || linkApex !== articleApex) return false;
  if (isSharedHostingApexHost(linkApex)) return false;
  return true;
}

function extractPublicationIdentitySignals(
  effectiveUrl: string,
  context?: PublicationAuthorContext
): {
  cleanHost: string;
  stemNormalized: string;
  stemSquashed: string;
  siteLabels: Set<string>;
} {
  const cleanHost = normalizeRegistryDomain(effectiveUrl);
  const apex = registrableHostForAuthorLink(cleanHost);
  let rawStem = "";
  if (cleanHost && apex) {
    if (isSharedHostingApexHost(apex) && cleanHost.length > apex.length + 1 && cleanHost.endsWith(`.${apex}`)) {
      rawStem = cleanHost.slice(0, -(apex.length + 1)).split(".")[0] || "";
    } else {
      rawStem = apex.split(".")[0] || "";
    }
  }
  const stemNormalized = normalizeAuthorMatchText(rawStem);
  const stemSquashed = stemNormalized.replace(/\s+/g, "");
  const siteLabels = new Set<string>();
  for (const label of [context?.siteName, context?.publisherName]) {
    const norm = label ? normalizeAuthorMatchText(label) : "";
    if (!norm) continue;
    siteLabels.add(norm);
    if (norm.startsWith("the ")) {
      const withoutThe = norm.slice(4).trim();
      if (withoutThe.length >= 4) siteLabels.add(withoutThe);
    }
  }
  return { cleanHost, stemNormalized, stemSquashed, siteLabels };
}

export function isBareSiteOrDomainAuthorName(
  name: string,
  effectiveUrl: string,
  context?: PublicationAuthorContext
): boolean {
  const cleaned = cleanTextWhitespace(name);
  if (!cleaned) return true;
  const rawLower = cleaned.toLowerCase();
  const { cleanHost, stemNormalized, siteLabels } = extractPublicationIdentitySignals(effectiveUrl, context);
  if (cleanHost && (rawLower === cleanHost || rawLower === `www.${cleanHost}`)) {
    return true;
  }
  const norm = normalizeAuthorMatchText(cleaned);
  if (!norm) return true;
  if (siteLabels.has(norm)) return true;
  if (stemNormalized.length >= 3 && norm === stemNormalized) {
    return true;
  }
  return false;
}

export function isPublicationDeskOrBoilerplateAuthor(
  name: string,
  effectiveUrl: string,
  context?: PublicationAuthorContext
): boolean {
  if (isBareSiteOrDomainAuthorName(name, effectiveUrl, context)) return true;
  const norm = normalizeAuthorMatchText(name);
  const tokens = norm.split(" ").filter(Boolean);
  if (tokens.length === 0) return true;

  const meaningful = tokens.filter((t) => !PUBLICATION_STOP_TOKENS.has(t));
  if (meaningful.length > 0 && meaningful.every((t) => PURE_DESK_ONLY_TOKENS.has(t))) {
    return true;
  }

  const { stemNormalized, stemSquashed, siteLabels } = extractPublicationIdentitySignals(effectiveUrl, context);
  const phrases: string[] = [];
  for (const label of siteLabels) {
    if (label.length >= 3) phrases.push(label);
  }
  if (stemNormalized.length >= 3 && !siteLabels.has(stemNormalized)) {
    phrases.push(stemNormalized);
  }

  for (const phrase of phrases) {
    const phraseTokens = phrase.split(" ").filter(Boolean);
    if (phraseTokens.length === 0 || phraseTokens.length >= tokens.length) continue;
    for (let start = 0; start <= tokens.length - phraseTokens.length; start += 1) {
      let matched = true;
      for (let j = 0; j < phraseTokens.length; j += 1) {
        if (tokens[start + j] !== phraseTokens[j]) {
          matched = false;
          break;
        }
      }
      if (!matched) continue;
      const remaining = [
        ...tokens.slice(0, start),
        ...tokens.slice(start + phraseTokens.length),
      ].filter((t) => !PUBLICATION_STOP_TOKENS.has(t));
      if (remaining.length > 0 && remaining.every((t) => PUBLICATION_DESK_TOKENS.has(t))) {
        return true;
      }
    }
  }

  if (stemSquashed.length >= 4 && tokens.length >= 2) {
    for (let start = 0; start < tokens.length; start += 1) {
      let acc = "";
      for (let end = start; end < tokens.length; end += 1) {
        acc += tokens[end];
        if (acc.length > stemSquashed.length) break;
        if (acc === stemSquashed) {
          const remaining = [...tokens.slice(0, start), ...tokens.slice(end + 1)].filter(
            (t) => !PUBLICATION_STOP_TOKENS.has(t)
          );
          if (remaining.length > 0 && remaining.every((t) => PUBLICATION_DESK_TOKENS.has(t))) {
            return true;
          }
          break;
        }
      }
    }
  }

  return false;
}

export function areAllPublicationBoilerplateAuthors(
  authors: ReadonlyArray<string>,
  effectiveUrl: string,
  context?: PublicationAuthorContext
): boolean {
  if (authors.length === 0) return true;
  return authors.every((author) => isPublicationDeskOrBoilerplateAuthor(author, effectiveUrl, context));
}

function getElementRegionTokens(el: Element): string {
  const rawClasses = (el.getAttribute("class") || "")
    .split(/\s+/)
    .filter((cls) => cls && !/^(?:tag|category|topic)-/i.test(cls))
    .join(" ");
  return [
    rawClasses,
    el.getAttribute("id") || "",
    el.getAttribute("aria-label") || "",
    el.getAttribute("data-component") || "",
    el.getAttribute("data-testid") || "",
    el.getAttribute("itemprop") || "",
  ]
    .join(" ")
    .trim();
}

function isSiteBannerHeader(el: Element): boolean {
  if (el.tagName.toLowerCase() !== "header") return false;
  const role = (el.getAttribute("role") || "").toLowerCase();
  if (role === "banner") return true;
  const attrs = getElementRegionTokens(el);
  if (attrs && SITE_BANNER_HEADER_RE.test(attrs)) return true;
  if (!el.closest("article") && el.querySelector("nav, [role='navigation']")) {
    return true;
  }
  return false;
}

function isExcludedAuthorElement(el: Element): boolean {
  const tag = el.tagName.toLowerCase();
  if (EXCLUDED_AUTHOR_TAGS.has(tag)) return true;
  if (tag === "header" && isSiteBannerHeader(el)) return true;
  const role = (el.getAttribute("role") || "").toLowerCase();
  if (EXCLUDED_AUTHOR_ROLES.has(role)) return true;
  if ((el.getAttribute("aria-hidden") || "").toLowerCase() === "true" || el.hasAttribute("hidden")) {
    return true;
  }
  if (tag === "body" || tag === "html" || tag === "main" || role === "main") {
    return false;
  }
  if (tag === "article" && !el.parentElement?.closest("article")) {
    return false;
  }
  const attrs = getElementRegionTokens(el);
  if (attrs && NEAR_H1_EXCLUDED_REGION_RE.test(attrs)) {
    return true;
  }
  return false;
}

function hasExcludedAuthorAncestor(el: Element, stopAt: Element | null = null): boolean {
  let cur: Element | null = el.parentElement;
  while (cur && cur !== stopAt) {
    if (isExcludedAuthorElement(cur)) return true;
    cur = cur.parentElement;
  }
  return false;
}

function collectVisibleAnchorText(node: Node): string {
  if (node.nodeType === 3) {
    return node.textContent || "";
  }
  if (node.nodeType !== 1) return "";
  const el = node as Element;
  const tag = el.tagName.toLowerCase();
  if (SKIP_ANCHOR_CHILD_TAGS.has(tag)) return "";
  if ((el.getAttribute("aria-hidden") || "").toLowerCase() === "true" || el.hasAttribute("hidden")) {
    return "";
  }
  if (tag === "br") return " ";
  let inner = "";
  for (const child of Array.from(el.childNodes)) {
    inner += collectVisibleAnchorText(child);
  }
  return BLOCK_SEPARATOR_TAGS.has(tag) ? ` ${inner} ` : inner;
}

function validateAndNormalizeNearH1AuthorName(rawText: string, articleTitle: string | null): string | null {
  let text = cleanTextWhitespace(rawText);
  if (!text) return null;
  text = text
    .replace(/^(?:by|author|written\s+by|words\s+by|text\s+by)\s*[:\-–—]?\s+/i, "")
    .replace(/^[,;:·•|/—–\-]+|[,;:·•|/—–\-]+$/g, "")
    .trim();
  if (text.length < 2 || text.length > 80) return null;
  if (!/\p{L}/u.test(text)) return null;
  if (/^\d/.test(text)) return null;
  if (text.startsWith("/") || AUTHOR_URL_OR_DOMAIN_RE.test(text)) return null;
  if (AUTHOR_DATE_MONTH_RE.test(text) || AUTHOR_RELATIVE_OR_METRIC_RE.test(text)) return null;
  if (/\d/.test(text) && parseIsoDate(text) !== null) return null;
  if (/[?!]/.test(text)) return null;

  const words = text.split(/\s+/).filter(Boolean);
  if (words.length > 10) return null;

  const lower = text.toLowerCase();
  if (AUTHOR_NAV_CTA_EXACT.has(lower) || AUTHOR_NAV_CTA_PREFIX_RE.test(lower)) {
    return null;
  }
  if (articleTitle && lower === articleTitle.toLowerCase()) {
    return null;
  }
  return text;
}

function normalizePathnameForCompare(pathname: string): string {
  return pathname.replace(/\/+$/, "").toLowerCase() || "/";
}

function extractNearH1AuthorCandidateFromAnchor(
  anchor: Element,
  effectiveUrl: string,
  articleUrl: URL,
  articleTitle: string | null
): NearH1AuthorCandidate | null {
  const rawHref = (anchor.getAttribute("href") || "").trim();
  if (!rawHref || rawHref.startsWith("#")) return null;

  const relTokens = (anchor.getAttribute("rel") || "")
    .toLowerCase()
    .split(/\s+/)
    .filter(Boolean);
  if (relTokens.includes("tag") || relTokens.includes("next") || relTokens.includes("prev")) {
    return null;
  }
  const hasAuthorRel = relTokens.includes("author");

  const resolved = resolveHttpUrl(rawHref, effectiveUrl);
  if (!resolved) return null;

  let linkUrl: URL;
  try {
    linkUrl = new URL(resolved);
  } catch {
    return null;
  }

  if (!isSameSiteAuthorLink(linkUrl, articleUrl)) return null;
  if (SOCIAL_SHARE_PATH_RE.test(linkUrl.pathname)) return null;
  if (AUTHOR_PAGINATION_PATH_RE.test(linkUrl.pathname)) return null;
  if (AUTHOR_FEED_OR_DATA_EXT_RE.test(linkUrl.pathname)) return null;
  for (const key of Array.from(linkUrl.searchParams.keys())) {
    if (AUTHOR_PAGINATION_QUERY_KEYS.has(key.toLowerCase())) return null;
  }

  const normalizedArticlePath = normalizePathnameForCompare(articleUrl.pathname);
  const normalizedLinkPath = normalizePathnameForCompare(linkUrl.pathname);
  if (normalizedLinkPath === normalizedArticlePath) return null;

  const pathMatch = AUTHOR_PROFILE_PATH_RE.exec(linkUrl.pathname);
  if (pathMatch) {
    let firstSeg = pathMatch[1] || "";
    try {
      firstSeg = decodeURIComponent(firstSeg);
    } catch {
      // Keep raw segment if percent-decoding fails
    }
    const cleanSeg = firstSeg.trim().toLowerCase();
    if (!cleanSeg || NON_PROFILE_AUTHOR_SEGMENTS.has(cleanSeg)) {
      return null;
    }
    if (/(?:^|\/)(?:feed|rss|atom)(?:\/|$)/i.test(linkUrl.pathname)) {
      return null;
    }
  } else if (!hasAuthorRel) {
    return null;
  }

  const rawText = collectVisibleAnchorText(anchor);
  const name = validateAndNormalizeNearH1AuthorName(rawText, articleTitle);
  if (!name) return null;

  linkUrl.hash = "";
  return {
    name,
    profileUrl: linkUrl.toString(),
  };
}

function scanElementForAuthorCandidates(
  container: Element,
  effectiveUrl: string,
  articleUrl: URL,
  articleTitle: string | null,
  skipSubtree: Element | null = null
): NearH1AuthorCandidate[] {
  if (isExcludedAuthorElement(container)) return [];
  const results: NearH1AuthorCandidate[] = [];
  const anchors = Array.from(container.querySelectorAll("a[href]"));
  for (const anchor of anchors) {
    if (skipSubtree && (anchor === skipSubtree || skipSubtree.contains(anchor))) continue;
    if (isExcludedAuthorElement(anchor) || hasExcludedAuthorAncestor(anchor, container)) continue;
    const candidate = extractNearH1AuthorCandidateFromAnchor(anchor, effectiveUrl, articleUrl, articleTitle);
    if (candidate) results.push(candidate);
  }
  return results;
}

function extractCompactBylineParagraphCandidates(
  p: Element,
  effectiveUrl: string,
  articleUrl: URL,
  articleTitle: string | null
): NearH1AuthorCandidate[] {
  if (p.tagName.toLowerCase() !== "p") return [];
  if (isExcludedAuthorElement(p)) return [];
  const fullText = cleanTextWhitespace(collectVisibleAnchorText(p));
  if (!fullText || fullText.length > 180) return [];

  const candidates = scanElementForAuthorCandidates(p, effectiveUrl, articleUrl, articleTitle);
  if (candidates.length === 0) return [];

  let residual = fullText;
  for (const candidate of candidates) {
    residual = residual.replace(candidate.name, " ");
  }
  residual = residual
    .replace(
      /\b(?:by|written\s+by|words\s+by|text\s+by|edited\s+by|interview\s+by|authors?|published(?:\s+on)?|updated(?:\s+on)?|posted(?:\s+on)?|and|with|on|in|jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b/gi,
      " "
    )
    .replace(/\d+/g, " ")
    .replace(/[^\p{L}]+/gu, " ")
    .trim();

  const leftoverWords = residual ? residual.split(/\s+/).filter(Boolean) : [];
  if (leftoverWords.length > 3 || residual.length > 28) {
    return [];
  }
  return candidates;
}

function isProseBodyParagraph(
  p: Element,
  effectiveUrl: string,
  articleUrl: URL,
  articleTitle: string | null
): boolean {
  if (p.tagName.toLowerCase() !== "p") return false;
  if (isExcludedAuthorElement(p)) return false;
  const text = cleanTextWhitespace(p.textContent || "");
  if (!text) return false;
  if (extractCompactBylineParagraphCandidates(p, effectiveUrl, articleUrl, articleTitle).length > 0) {
    return false;
  }
  if (text.length < 260 && SUBTITLE_P_CLASS_RE.test(getElementRegionTokens(p))) {
    return false;
  }
  return true;
}

function containsProseBodyParagraph(
  el: Element,
  effectiveUrl: string,
  articleUrl: URL,
  articleTitle: string | null
): boolean {
  for (const p of Array.from(el.querySelectorAll("p"))) {
    if (isProseBodyParagraph(p, effectiveUrl, articleUrl, articleTitle)) {
      return true;
    }
  }
  return false;
}

function looksLikeRelatedOrCardContainer(el: Element): boolean {
  if (el.querySelector("article")) return true;
  for (const heading of Array.from(el.querySelectorAll("h2, h3, h4, h5, h6"))) {
    if (heading.querySelector("a[href]")) return true;
    const text = cleanTextWhitespace(heading.textContent || "");
    if (text && RELATED_SECTION_HEADING_RE.test(text)) return true;
  }
  return false;
}

function isSiteLogoHomeH1(h1: Element, effectiveUrl: string, articleUrl: URL): boolean {
  const link = h1.querySelector("a[href]");
  if (!link) return false;
  const h1Text = cleanTextWhitespace(h1.textContent || "");
  const linkText = cleanTextWhitespace(link.textContent || "");
  if (!h1Text || h1Text !== linkText) return false;
  const resolved = resolveHttpUrl(link.getAttribute("href"), effectiveUrl);
  if (!resolved) return false;
  try {
    const target = new URL(resolved);
    if (!isSameSiteAuthorLink(target, articleUrl)) return false;
    const targetPath = normalizePathnameForCompare(target.pathname);
    const articlePath = normalizePathnameForCompare(articleUrl.pathname);
    return targetPath === "/" && articlePath !== "/";
  } catch {
    return false;
  }
}

function findPrimaryArticleH1(doc: Document, effectiveUrl: string, articleUrl: URL): Element | null {
  const h1s = Array.from(doc.querySelectorAll("h1"));
  let fallbackH1: Element | null = null;
  for (const h1 of h1s) {
    if (isExcludedAuthorElement(h1) || hasExcludedAuthorAncestor(h1)) continue;
    const text = cleanTextWhitespace(h1.textContent || "");
    if (!text) continue;
    if (isSiteLogoHomeH1(h1, effectiveUrl, articleUrl)) continue;
    if (h1.closest("article, main, [role='main']")) {
      return h1;
    }
    if (!fallbackH1) {
      fallbackH1 = h1;
    }
  }
  return fallbackH1;
}

function deprioritizePublicationDeskAuthors(
  authors: ReadonlyArray<string>,
  effectiveUrl: string,
  context?: PublicationAuthorContext
): string[] {
  if (authors.length <= 1) return [...authors];
  const individuals = authors.filter(
    (author) => !isPublicationDeskOrBoilerplateAuthor(author, effectiveUrl, context)
  );
  return individuals.length > 0 ? individuals : [...authors];
}

function isDefuddleBylineBackedOnlyByExcludedOrProseLink(
  name: string,
  doc: Document,
  effectiveUrl: string
): boolean {
  const targetNorm = normalizeAuthorMatchText(name);
  if (!targetNorm) return true;

  // Structured meta tags that Defuddle also inspects always count as explicit backing.
  const extraMeta = getMetaContent(doc, ["sailthru.author", "byl", "authorList", "citation_author"]);
  if (extraMeta && normalizeAuthorMatchText(extraMeta).includes(targetNorm)) {
    return false;
  }

  let articleUrl: URL;
  try {
    articleUrl = new URL(effectiveUrl);
  } catch {
    return false;
  }

  const matchingAuthorLinks = Array.from(doc.querySelectorAll('a[href*="/author/"]')).filter((anchor) => {
    const cleaned = cleanTextWhitespace(collectVisibleAnchorText(anchor));
    return normalizeAuthorMatchText(cleaned) === targetNorm;
  });
  if (matchingAuthorLinks.length === 0) {
    return false;
  }

  // If any explicit non-excluded byline/author element backs this name, keep it.
  const primaryH1 = findPrimaryArticleH1(doc, effectiveUrl, articleUrl);
  const articleTitle = primaryH1 ? cleanTextWhitespace(primaryH1.textContent || "") || null : null;
  const isNodeInExcludedOrProse = (el: Element): boolean => {
    if (isExcludedAuthorElement(el) || hasExcludedAuthorAncestor(el)) return true;
    let cur: Element | null = el.parentElement;
    while (cur) {
      if (looksLikeRelatedOrCardContainer(cur)) return true;
      if (cur.tagName.toLowerCase() === "p" && isProseBodyParagraph(cur, effectiveUrl, articleUrl, articleTitle)) {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  };

  for (const explicitEl of Array.from(doc.querySelectorAll('[itemprop="author"], [rel~="author"], .author, .byline'))) {
    if (isNodeInExcludedOrProse(explicitEl)) continue;
    const text = normalizeAuthorMatchText(explicitEl.textContent || "");
    if (text && text.includes(targetNorm)) return false;
  }

  // Otherwise check whether at least one matching a[href*="/author/"] sits cleanly outside excluded/prose/related regions
  // and passes our strict near-<h1> or pre-prose author link validation.
  const validNearH1Names = new Set(
    extractNearH1AuthorLinks(doc, effectiveUrl).map((c) => normalizeAuthorMatchText(c.name))
  );
  if (validNearH1Names.has(targetNorm)) return false;

  for (const anchor of matchingAuthorLinks) {
    if (isNodeInExcludedOrProse(anchor)) continue;
    const candidate = extractNearH1AuthorCandidateFromAnchor(anchor, effectiveUrl, articleUrl, articleTitle);
    if (!candidate) continue;
    // Reject if the link only appears AFTER a prose body paragraph (e.g. bottom related/unclassed footer box)
    const articleRoot = anchor.closest("article, main, [role='main']") || doc.body;
    if (articleRoot) {
      let sawProseBefore = false;
      for (const p of Array.from(articleRoot.querySelectorAll("p"))) {
        if (!isProseBodyParagraph(p, effectiveUrl, articleUrl, articleTitle)) continue;
        // Compare document order via compareDocumentPosition when available
        if (typeof p.compareDocumentPosition === "function") {
          const pos = p.compareDocumentPosition(anchor);
          if ((pos & 4) !== 0) {
            sawProseBefore = true;
            break;
          }
        }
      }
      if (sawProseBefore) continue;
    }
    return false;
  }

  return true;
}

function filterNearH1AuthorCandidates(
  candidates: ReadonlyArray<NearH1AuthorCandidate>,
  effectiveUrl: string,
  context?: PublicationAuthorContext
): NearH1AuthorCandidate[] {
  const deduped: NearH1AuthorCandidate[] = [];
  const seen = new Set<string>();
  for (const candidate of candidates) {
    const key = normalizeAuthorMatchText(candidate.name);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    deduped.push(candidate);
  }
  if (deduped.length === 0) return [];

  const nonBare = deduped.filter(
    (candidate) => !isBareSiteOrDomainAuthorName(candidate.name, effectiveUrl, context)
  );
  if (nonBare.length === 0) return [];

  if (nonBare.length > 1) {
    const individuals = nonBare.filter(
      (candidate) => !isPublicationDeskOrBoilerplateAuthor(candidate.name, effectiveUrl, context)
    );
    if (individuals.length > 0) {
      return individuals.slice(0, 8);
    }
  }

  return nonBare.slice(0, 8);
}

/**
 * Signal-driven near-`<h1>` author profile link fallback (ZERO site/domain whitelists).
 * Scans ONLY the compact article header/intro region tightly anchored to the primary article `<h1>`
 * before body prose `<p>` paragraphs, strictly excluding `<nav>`, site banner `<header>`,
 * `<footer>`, `<aside>`, comments, and related-articles widgets.
 */
export function extractNearH1AuthorLinks(
  doc: Document,
  effectiveUrl: string,
  options?: PublicationAuthorContext
): NearH1AuthorCandidate[] {
  let articleUrl: URL;
  try {
    articleUrl = new URL(effectiveUrl);
  } catch {
    return [];
  }

  const primaryH1 = findPrimaryArticleH1(doc, effectiveUrl, articleUrl);
  if (!primaryH1) return [];
  const articleTitle = cleanTextWhitespace(primaryH1.textContent || "") || null;
  const collected: NearH1AuthorCandidate[] = [];

  const hasDistinctIndividual = (list: ReadonlyArray<NearH1AuthorCandidate>): boolean =>
    list.some((c) => !isPublicationDeskOrBoilerplateAuthor(c.name, effectiveUrl, options));

  const isDocumentContainer = (el: Element): boolean => {
    const tag = el.tagName.toLowerCase();
    const role = (el.getAttribute("role") || "").toLowerCase();
    return tag === "body" || tag === "html" || tag === "main" || tag === "article" || role === "main";
  };

  // 1. Scan primaryH1's immediate compact header/intro container (when it has no prose <p>)
  const immediateParent = primaryH1.parentElement;
  if (
    immediateParent &&
    !isDocumentContainer(immediateParent) &&
    !isExcludedAuthorElement(immediateParent) &&
    !hasExcludedAuthorAncestor(immediateParent) &&
    !looksLikeRelatedOrCardContainer(immediateParent) &&
    !containsProseBodyParagraph(immediateParent, effectiveUrl, articleUrl, articleTitle)
  ) {
    const extraChars =
      cleanTextWhitespace(immediateParent.textContent || "").length - (articleTitle?.length || 0);
    if (extraChars <= 800) {
      const parentRaw = scanElementForAuthorCandidates(
        immediateParent,
        effectiveUrl,
        articleUrl,
        articleTitle,
        primaryH1
      );
      if (parentRaw.length > 0) {
        collected.push(...parentRaw);
        const filtered = filterNearH1AuthorCandidates(collected, effectiveUrl, options);
        if (filtered.length > 0 && hasDistinctIndividual(filtered)) {
          return filtered;
        }
      }
    }
  }

  // 2. Walk immediate following siblings of primaryH1 (and up to 2 compact heading-only wrapper ancestors)
  //    strictly before the first prose <p> body paragraph.
  const anchorsToWalk: Element[] = [primaryH1];
  let climb: Element | null = immediateParent;
  for (let depth = 0; depth < 2 && climb; depth += 1) {
    if (
      isDocumentContainer(climb) ||
      isExcludedAuthorElement(climb) ||
      hasExcludedAuthorAncestor(climb) ||
      looksLikeRelatedOrCardContainer(climb) ||
      containsProseBodyParagraph(climb, effectiveUrl, articleUrl, articleTitle)
    ) {
      break;
    }
    const extraChars = cleanTextWhitespace(climb.textContent || "").length - (articleTitle?.length || 0);
    if (extraChars > 600) break;
    anchorsToWalk.push(climb);
    climb = climb.parentElement;
  }

  const collectFromSibling = (sib: Element): "continue" | "break" => {
    const tag = sib.tagName.toLowerCase();
    if (tag === "footer" || looksLikeRelatedOrCardContainer(sib)) {
      return "break";
    }
    if (isExcludedAuthorElement(sib)) {
      const attrs = getElementRegionTokens(sib);
      if (attrs && NEAR_H1_TERMINATING_REGION_RE.test(attrs)) {
        return "break";
      }
      return "continue";
    }
    if (tag === "p") {
      const bylineCands = extractCompactBylineParagraphCandidates(sib, effectiveUrl, articleUrl, articleTitle);
      if (bylineCands.length > 0) {
        collected.push(...bylineCands);
        return "continue";
      }
      if (!isProseBodyParagraph(sib, effectiveUrl, articleUrl, articleTitle)) {
        return "continue";
      }
      return "break";
    }
    if (containsProseBodyParagraph(sib, effectiveUrl, articleUrl, articleTitle)) {
      // Inspect only leading non-prose header children BEFORE the first prose <p> inside this container
      const leadingChildren = Array.from(sib.children).slice(0, 3);
      for (const child of leadingChildren) {
        const childTag = child.tagName.toLowerCase();
        if (childTag === "footer" || looksLikeRelatedOrCardContainer(child)) break;
        if (isExcludedAuthorElement(child)) {
          const attrs = getElementRegionTokens(child);
          if (attrs && NEAR_H1_TERMINATING_REGION_RE.test(attrs)) break;
          continue;
        }
        if (childTag === "p") {
          const bylineCands = extractCompactBylineParagraphCandidates(
            child,
            effectiveUrl,
            articleUrl,
            articleTitle
          );
          if (bylineCands.length > 0) {
            collected.push(...bylineCands);
            continue;
          }
          if (!isProseBodyParagraph(child, effectiveUrl, articleUrl, articleTitle)) continue;
          break;
        }
        if (containsProseBodyParagraph(child, effectiveUrl, articleUrl, articleTitle)) break;
        if (cleanTextWhitespace(child.textContent || "").length <= 800) {
          collected.push(
            ...scanElementForAuthorCandidates(child, effectiveUrl, articleUrl, articleTitle)
          );
        }
      }
      return "break";
    }
    if (cleanTextWhitespace(sib.textContent || "").length <= 800) {
      collected.push(...scanElementForAuthorCandidates(sib, effectiveUrl, articleUrl, articleTitle));
    }
    return "continue";
  };

  for (const anchorEl of anchorsToWalk) {
    let sib = anchorEl.nextElementSibling;
    let steps = 0;
    while (sib && steps < 6) {
      steps += 1;
      if (collectFromSibling(sib) === "break") break;
      sib = sib.nextElementSibling;
    }
    const filtered = filterNearH1AuthorCandidates(collected, effectiveUrl, options);
    if (filtered.length > 0 && hasDistinctIndividual(filtered)) {
      return filtered;
    }
  }

  const afterFollowing = filterNearH1AuthorCandidates(collected, effectiveUrl, options);
  if (afterFollowing.length > 0) {
    return afterFollowing;
  }

  // 3. Fallback: immediate preceding compact metadata sibling inside <article>/<main>
  if (primaryH1.closest("article, main, [role='main']")) {
    const outerAnchor = anchorsToWalk[anchorsToWalk.length - 1];
    const prev = outerAnchor.previousElementSibling;
    if (
      prev &&
      prev.tagName.toLowerCase() !== "header" &&
      !isExcludedAuthorElement(prev) &&
      !looksLikeRelatedOrCardContainer(prev) &&
      !containsProseBodyParagraph(prev, effectiveUrl, articleUrl, articleTitle) &&
      cleanTextWhitespace(prev.textContent || "").length <= 240 &&
      prev.querySelectorAll("a[href]").length <= 6
    ) {
      const prevRaw = scanElementForAuthorCandidates(prev, effectiveUrl, articleUrl, articleTitle);
      const filtered = filterNearH1AuthorCandidates(prevRaw, effectiveUrl, options);
      if (filtered.length > 0) {
        return filtered;
      }
    }
  }

  return [];
}

function parsePositiveInt(raw: string | null | undefined): number | null {
  if (!raw || !/^\d+$/.test(raw.trim())) return null;
  const value = Number.parseInt(raw.trim(), 10);
  return value > 0 ? value : null;
}

function canonicalDocumentUrl(doc: Document, effectiveUrl: string): string {
  const canonicalLink = doc.querySelector('link[rel="canonical"]')?.getAttribute("href") || null;
  const ogUrl = getMetaContent(doc, ["og:url", "twitter:url"]);
  const resolved = resolveHttpUrl(canonicalLink || ogUrl || effectiveUrl, effectiveUrl);
  if (!resolved) return effectiveUrl;
  const safe = validateSafePublicHttpUrl(resolved, effectiveUrl);
  if (!safe.ok) return effectiveUrl;
  try {
    const effectiveHost = new URL(effectiveUrl).hostname.toLowerCase().replace(/^www\./, "");
    const canonicalHost = safe.url.hostname.toLowerCase().replace(/^www\./, "");
    // Publisher-controlled canonical/OG metadata is an identity hint, not authorization to
    // re-key one site's extracted body under another site's URL. Cross-site canonicalization
    // must come from URL Resolver's verified redirect/adapter chain instead.
    if (canonicalHost !== effectiveHost) return effectiveUrl;
  } catch {
    return effectiveUrl;
  }
  return safe.url.toString();
}

function classifyOriginCoverKind(
  url: string,
  authorAvatarUrl: string | null,
  source: OriginCoverCandidate["source"]
): OriginCoverKind {
  if (authorAvatarUrl && normalizeImageLookupKey(url) === normalizeImageLookupKey(authorAvatarUrl)) {
    return "author_portrait";
  }
  const lower = url.toLowerCase();
  if (NOISE_IMAGE_URL_RE.test(lower) || /(?:^|[\/_-])(logo|brand|favicon|apple-touch-icon|mask-icon)(?:[\/_.-]|$)/.test(lower)) {
    return "publisher_logo";
  }
  if (source === "json_ld" || source === "defuddle" || source === "unknown") {
    return "generic_site_image";
  }
  return "editorial_image";
}

/**
 * Shared metadata-only origin extraction contract used by Discover and full-content import.
 * It intentionally uses Defuddle's maintained metadata extraction first, with DOM/OpenGraph
 * and JSON-LD only as supporting evidence/fallbacks. No article body is required or returned.
 */
export function extractOriginMetadataFromHtml(rawHtml: string, effectiveUrl: string): OriginMetadata {
  const { document: fullDocument } = parseHTML(rawHtml);
  const visibleBodyText = normalizeVisibleText(fullDocument.body?.textContent || "");
  const botChallenge = isBotChallengeShell(rawHtml, visibleBodyText);
  const lowerHtml = rawHtml.toLowerCase();
  const headEnd = lowerHtml.indexOf("</head>");
  const doc = headEnd >= 0
    ? parseHTML(rawHtml.slice(0, headEnd + "</head>".length)).document
    : fullDocument;
  const canonicalUrl = canonicalDocumentUrl(doc, effectiveUrl);
  const jsonLd = extractJsonLdMetadata(doc, effectiveUrl);
  const evidence = new Set<string>();

  let defuddleMeta: {
    title?: string;
    description?: string;
    image?: string;
    language?: string;
    published?: string;
    author?: string;
    site?: string;
  } | null = null;
  try {
    const headHtml = doc.querySelector("head")?.outerHTML || "";
    const htmlLangAttr = doc.documentElement?.getAttribute("lang");
    const metadataOnlyHtml = `<!doctype html><html${htmlLangAttr ? ` lang="${htmlLangAttr.replace(/"/g, "&quot;")}"` : ""}>${headHtml}<body></body></html>`;
    const { document: defuddleDoc } = parseHTML(metadataOnlyHtml);
    const parsed = new Defuddle(defuddleDoc, {
      url: effectiveUrl,
      useAsync: false,
      removeImages: false,
    }).parse();
    defuddleMeta = parsed || null;
    if (defuddleMeta) evidence.add("defuddle_metadata");
  } catch {
    defuddleMeta = null;
  }

  const ogTitle = getMetaContent(doc, ["og:title", "twitter:title"]);
  const docTitle = doc.title ? cleanTextWhitespace(doc.title) : null;
  const rawTitle =
    (botChallenge && ogTitle ? ogTitle : cleanTextWhitespace(defuddleMeta?.title || "")) ||
    ogTitle ||
    jsonLd.publisherName ||
    docTitle ||
    cleanFallbackTitle(canonicalUrl);
  const title = botChallenge && BOT_CHALLENGE_TITLE_RE.test(rawTitle) ? cleanFallbackTitle(canonicalUrl) : rawTitle;
  if (defuddleMeta?.title) evidence.add("defuddle:title");
  else if (ogTitle) evidence.add("meta:og_title");

  const metaAuthor = getMetaContent(doc, ["author", "article:author", "parsely-author", "dc.creator"]);
  let authors = splitOriginAuthors(defuddleMeta?.author);
  if (authors.length > 0) evidence.add("defuddle:author");
  if (authors.length === 0 && jsonLd.authorNames.length > 0) {
    authors = jsonLd.authorNames;
    evidence.add("jsonld:author");
  }
  if (authors.length === 0) {
    authors = splitOriginAuthors(metaAuthor);
    if (authors.length > 0) evidence.add("meta:author");
  }

  const siteName = getMetaContent(doc, ["og:site_name", "application-name"]);
  const defuddleSite = cleanTextWhitespace(defuddleMeta?.site || "");
  const authorContext: PublicationAuthorContext = {
    siteName: siteName || null,
    publisherName: jsonLd.publisherName,
  };
  if (
    !botChallenge &&
    (authors.length === 0 || areAllPublicationBoilerplateAuthors(authors, effectiveUrl, authorContext))
  ) {
    const nearH1Candidates = extractNearH1AuthorLinks(fullDocument, effectiveUrl, authorContext);
    if (
      nearH1Candidates.length > 0 &&
      (authors.length === 0 ||
        nearH1Candidates.some(
          (candidate) => !isPublicationDeskOrBoilerplateAuthor(candidate.name, effectiveUrl, authorContext)
        ))
    ) {
      authors = nearH1Candidates.map((candidate) => candidate.name);
      evidence.add("dom:near_h1_author");
    }
  }
  const authorNamesLower = new Set(authors.map((author) => author.toLowerCase()));
  const publisher =
    jsonLd.publisherName ||
    siteName ||
    (defuddleSite && !authorNamesLower.has(defuddleSite.toLowerCase()) ? defuddleSite : null);
  if (publisher) {
    evidence.add(defuddleSite === publisher ? "defuddle:site" : "publisher_metadata");
  }

  const description =
    cleanTextWhitespace(defuddleMeta?.description || "") ||
    getMetaContent(doc, ["og:description", "description", "twitter:description"]);
  if (description) evidence.add(defuddleMeta?.description ? "defuddle:description" : "meta:description");

  const timeEl = doc.querySelector("time[datetime]");
  const publishedAt =
    parseIsoDate(defuddleMeta?.published) ||
    jsonLd.publishedAt ||
    parseIsoDate(
      getMetaContent(doc, [
        "article:published_time",
        "og:article:published_time",
        "pubdate",
        "publishdate",
        "dc.date.issued",
        "date",
      ])
    ) ||
    parseIsoDate(timeEl?.getAttribute("datetime"));
  if (publishedAt) evidence.add(defuddleMeta?.published ? "defuddle:published" : "date_metadata");

  const htmlLang = doc.documentElement?.getAttribute("lang") || null;
  const language =
    cleanTextWhitespace(defuddleMeta?.language || "") ||
    getMetaContent(doc, ["og:locale", "content-language"]) ||
    (htmlLang ? cleanTextWhitespace(htmlLang) : null);

  const ogImageRaw = getMetaContent(doc, ["og:image:secure_url", "og:image"]);
  const twitterImageRaw = getMetaContent(doc, ["twitter:image", "twitter:image:src"]);
  const defuddleImageRaw = defuddleMeta?.image || null;
  const rawImage = defuddleImageRaw || ogImageRaw || twitterImageRaw;
  const resolvedImageRaw = resolveHttpUrl(rawImage, effectiveUrl);
  const safeImage = resolvedImageRaw ? validateSafePublicHttpUrl(resolvedImageRaw, effectiveUrl) : null;
  const resolvedImage = safeImage?.ok ? safeImage.url.toString() : null;
  let cover: OriginCoverCandidate | null = null;
  if (resolvedImage && !NOISE_IMAGE_URL_RE.test(resolvedImage)) {
    let source: OriginCoverCandidate["source"] = "unknown";
    if (ogImageRaw && normalizeImageLookupKey(resolvedImage) === normalizeImageLookupKey(resolveHttpUrl(ogImageRaw, effectiveUrl) || ogImageRaw)) {
      source = "open_graph";
    } else if (
      twitterImageRaw &&
      normalizeImageLookupKey(resolvedImage) === normalizeImageLookupKey(resolveHttpUrl(twitterImageRaw, effectiveUrl) || twitterImageRaw)
    ) {
      source = "twitter_card";
    } else if (defuddleImageRaw) {
      source = "defuddle";
    }
    const coverEvidence = [`image:${source}`];
    if (defuddleImageRaw) coverEvidence.push("defuddle:image");
    cover = {
      url: resolvedImage,
      width: parsePositiveInt(getMetaContent(doc, ["og:image:width"])),
      height: parsePositiveInt(getMetaContent(doc, ["og:image:height"])),
      kind: classifyOriginCoverKind(resolvedImage, jsonLd.authorAvatarUrl, source),
      source,
      evidence: coverEvidence,
    };
    evidence.add("cover_image_metadata");
  }

  const missingCritical = !title || title === cleanFallbackTitle(canonicalUrl);
  const extractionStatus: OriginMetadata["extraction_status"] = missingCritical ? "partial" : "ok";
  const hasMeaningfulOgTitle = Boolean(ogTitle && !BOT_CHALLENGE_TITLE_RE.test(ogTitle));
  const hasArticleMetadataEvidence = Boolean(hasMeaningfulOgTitle || cover || publishedAt || authors.length > 0);
  if (botChallenge) {
    evidence.add("bot_challenge_shell");
    if (!hasArticleMetadataEvidence) {
      return {
        extraction_scope: "metadata_only",
        extraction_status: "failed",
        canonical_url: canonicalUrl,
        title,
        authors,
        publisher,
        description,
        published_at: publishedAt,
        language,
        cover,
        access_state: "access_restricted",
        failure_reason: "bot_challenge_shell",
        evidence: Array.from(evidence),
        metadata_provider: "none",
      };
    }
  }
  return {
    extraction_scope: "metadata_only",
    extraction_status: botChallenge ? "partial" : extractionStatus,
    canonical_url: canonicalUrl,
    title,
    authors,
    publisher,
    description,
    published_at: publishedAt,
    language,
    cover,
    access_state: botChallenge ? "access_restricted" : "metadata_only",
    failure_reason: botChallenge ? "bot_challenge_shell" : null,
    evidence: Array.from(evidence),
    metadata_provider: defuddleMeta ? "defuddle" : "dom_metadata",
  };
}

async function fetchMetadataOnlyHtml(
  targetUrl: string,
  timeoutMs: number,
  maxBytes: number
): Promise<{ html: string; status: number; contentType: string }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetch(targetUrl, {
      method: "GET",
      redirect: "manual",
      signal: controller.signal,
      headers: {
        "User-Agent": DESKTOP_USER_AGENT,
        Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      throw new HttpStatusError(resp.status);
    }
    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    if (contentType && !contentType.includes("text/html") && !contentType.includes("application/xhtml")) {
      await resp.body?.cancel().catch(() => {});
      throw new Error("unsupported_content_type");
    }
    const reader = resp.body?.getReader();
    if (!reader) {
      return { html: (await resp.text()).slice(0, maxBytes), status: resp.status, contentType };
    }
    const decoder = new TextDecoder();
    let html = "";
    let total = 0;
    while (total < maxBytes) {
      const { done, value } = await reader.read();
      if (done || !value) break;
      total += value.byteLength;
      html += decoder.decode(value, { stream: true });
      if (html.includes("</head>")) break;
    }
    await reader.cancel().catch(() => {});
    return { html, status: resp.status, contentType };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Fetch only the metadata-bearing head/start of a resolved public article URL.
 * URL Resolver performs safe redirect resolution and SSRF validation first; when its
 * prefetched response is available it is reused instead of fetching the article twice.
 */
export async function fetchOriginMetadata(
  targetUrl: string,
  env?: ExtractEnv,
  ctx?: ExecutionContext,
  options?: { timeoutMs?: number; maxBytes?: number; forceRefresh?: boolean; allowUrl?: (url: string) => boolean }
): Promise<OriginMetadata> {
  const originalUrl = targetUrl;
  const initialValidation = validateSafePublicHttpUrl(targetUrl);
  if (!initialValidation.ok) {
    return {
      extraction_scope: "metadata_only",
      extraction_status: "failed",
      canonical_url: targetUrl,
      original_url: originalUrl,
      title: cleanFallbackTitle(targetUrl),
      authors: [],
      publisher: null,
      description: null,
      published_at: null,
      language: null,
      cover: null,
      access_state: "access_restricted",
      failure_reason: initialValidation.reason,
      evidence: ["url_resolver:ssrf_guard"],
      metadata_provider: "none",
    };
  }

  const timeoutMs = options?.timeoutMs ?? 3_000;
  const maxBytes = options?.maxBytes ?? 128 * 1024;
  try {
    const resolution = await resolveCanonicalUrl(initialValidation.url.toString(), env, ctx, {
      forceRefresh: options?.forceRefresh,
      context: "discover",
      allowUrl: options?.allowUrl,
      maxHtmlBytes: maxBytes,
      totalTimeoutMs: timeoutMs,
    });
    // A cached canonical URL need not pass through the network redirect loop.
    const restricted = options?.allowUrl && !options.allowUrl(resolution.resolvedUrl || targetUrl);
    if (restricted || resolution.status === "blocked" || resolution.status === "failed" || resolution.status === "unresolved") {
      return {
        extraction_scope: "metadata_only",
        extraction_status: "failed",
        canonical_url: resolution.resolvedUrl || initialValidation.url.toString(),
        original_url: originalUrl,
        title: cleanFallbackTitle(initialValidation.url.toString()),
        authors: [],
        publisher: resolution.wrapperMeta?.publisher || null,
        description: resolution.wrapperMeta?.description || null,
        published_at: null,
        language: null,
        cover: null,
        access_state:
          restricted || resolution.status === "blocked" || resolution.fallbackReason === "http_401" || resolution.fallbackReason === "http_403"
            ? "access_restricted"
            : "transient_error",
        failure_reason: restricted ? "publisher_restricted" : resolution.fallbackReason || `url_resolution_${resolution.status}`,
        evidence: ["url_resolver"],
        metadata_provider: "none",
      };
    }

    let html = resolution.prefetchedHtml || "";
    const effectiveUrl = resolution.resolvedUrl || initialValidation.url.toString();
    if (!html.trim()) {
      const finalValidation = validateSafePublicHttpUrl(effectiveUrl);
      if (!finalValidation.ok) {
        throw new Error(`unsafe_resolved_url_${finalValidation.reason}`);
      }
      const fetched = await fetchMetadataOnlyHtml(finalValidation.url.toString(), timeoutMs, maxBytes);
      html = fetched.html;
    }
    if (!html.trim()) {
      throw new Error("empty_metadata_html");
    }
    const metadata = extractOriginMetadataFromHtml(html, effectiveUrl);
    return {
      ...metadata,
      original_url: originalUrl !== metadata.canonical_url ? originalUrl : null,
    };
  } catch (error) {
    const status = error instanceof HttpStatusError ? error.status : null;
    return {
      extraction_scope: "metadata_only",
      extraction_status: "failed",
      canonical_url: initialValidation.url.toString(),
      original_url: originalUrl,
      title: cleanFallbackTitle(initialValidation.url.toString()),
      authors: [],
      publisher: null,
      description: null,
      published_at: null,
      language: null,
      cover: null,
      access_state: status === 401 || status === 403 ? "access_restricted" : "transient_error",
      failure_reason: status ? `http_${status}` : error instanceof Error && error.name === "AbortError" ? "metadata_fetch_timeout" : "metadata_fetch_failed",
      evidence: ["metadata_fetch"],
      metadata_provider: "none",
    };
  }
}

export interface ExtractedBlock {
  locator_id: string;
  position: number;
  block_type: MarkdownBlockType;
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans?: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
  type?: "video";
  text?: string;
  image_url?: string | null;
  poster?: string | null;
  video_url?: string | null;
  embed_url?: string | null;
  duration_seconds?: number | null;
  provider?: string | null;
}

export interface ExtractionQualitySignals {
  raw_img_count: number;
  extracted_image_count: number;
  has_cover_image: boolean;
  word_count: number;
  image_retention_ratio: number;
}

export interface WebExtractResponse {
  title: string;
  authors: string[];
  site_name?: string | null;
  theme_color?: string | null;
  author_id?: string | null;
  author_avatar_url: string | null;
  author_profile_url?: string | null;
  summary: string;
  hero_image_url: string | null;
  hero_video_url?: string | null;
  hero_video_embed_url?: string | null;
  hero_video_poster_url?: string | null;
  hero_video_duration_seconds?: number | null;
  hero_video_provider?: string | null;
  content_type?: "article" | "video";
  published_at: string | null;
  estimated_reading_minutes: number;
  content_format?: "markdown_v1";
  markdown_body?: string;
  content_sha256?: string;
  sidecar?: MarkdownSidecar;
  blocks: ExtractedBlock[];
  quality_signals?: ExtractionQualitySignals;
  extractor_provider?: ExtractorProvider;
  skipped_providers?: string[];
  access_state?:
    | "public_full"
    | "paywall_preview"
    | "paywall_direct"
    | "partial_extraction"
    | "fetch_failed";
  fallback_reason?: string | null;
  paywall_policy?: PaywallPolicyLabel;
  is_paywall_allowlisted?: boolean;
  canonical_url?: string;
  original_url?: string | null;
  url_resolution?: {
    status: string;
    provider: string;
    adapter_name: string | null;
    hop_count: number;
    cache_hit: boolean;
    latency_ms: number;
    credits_used: number;
    fallback_reason: string | null;
  };
  suggested_tags?: string[];
  x_content_kind?: "x_article" | "x_post";
  x_identity?: string;
}

interface RawBlock {
  block_type: ExtractedBlock["block_type"];
  level: number | null;
  plain_text: string;
  media_ref: string | null;
  rich_spans?: MarkdownRichSpan[];
  media_meta?: Record<string, unknown> | null;
  md_fragment?: string;
  alt?: string | null;
  video_url?: string | null;
  embed_url?: string | null;
  duration_seconds?: number | null;
  provider?: string | null;
}

interface JsonLdVideoObject {
  embedUrl: string | null;
  contentUrl: string | null;
  thumbnailUrl: string | null;
  durationSeconds: number | null;
  name: string | null;
  description: string | null;
}

interface HeroVideoMetadata {
  videoUrl: string;
  embedUrl: string | null;
  posterUrl: string | null;
  durationSeconds: number | null;
  provider: string | null;
  caption: string | null;
}

interface JsonLdMetadata {
  authorNames: string[];
  authorAvatarUrl: string | null;
  authorProfileUrl: string | null;
  publisherName: string | null;
  publishedAt: string | null;
  videoObject: JsonLdVideoObject | null;
  isAccessibleForFree: boolean | null;
  declaredWordCount: number | null;
}

const DESKTOP_USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
const MOBILE_USER_AGENT =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

const FETCH_TIMEOUT_MS = 10_000;
const MAX_HTML_BYTES = 4 * 1024 * 1024; // 4 MB safety cap

const NOISE_CONTAINER_SELECTOR = [
  "script",
  "style",
  "noscript",
  "template",
  "svg",
  "canvas",
  "form",
  "button",
  "input",
  "select",
  "textarea",
  "nav",
  "footer",
  "aside",
  "[role='navigation']",
  "[role='banner']",
  "[role='contentinfo']",
  "[role='complementary']",
  "[aria-hidden='true']",
  "#comments",
  ".comments",
  "#disqus_thread",
  "#respond",
  "#js_tags",
  "#js_profile_qrcode",
  ".qr_code_pc",
  ".qr_code_pc_outer",
  ".rich_media_tool",
  ".reward_area",
  ".original_area_primary",
  ".js_underline_content",
].join(",");

const COMMENT_WIDGET_CLASS_ID_RE =
  /(?:^|[\s_-])(comments?[-_]{0,2}(?:section|list|area|box|wrap(?:per)?|container|thread|feed|brief|item|card|footer|header|dialog|modal|form|reply|replies|more|count|panel|drawer|preview)|emoji[-_]{1,2}reactions?(?:[-_]{1,2}(?:list|item|bar|box|wrap(?:per)?|btn))?|reactions?[-_]{1,2}(?:list|bar|box|wrap(?:per)?|container|panel|buttons?)|disqus[-_]{0,2}thread)(?:$|[\s_-])/i;

const NOISE_CLASS_ID_RE =
  /(?:^|[\s_-])(author[-_]{0,2}bio|author[-_]{0,2}card|author[-_]{0,2}box|author[-_]{0,2}info|writer[-_]{0,2}bio|about[-_]{0,2}author|byline[-_]{0,2}card|qrcode|qr[-_]{0,2}code|share[-_]{0,2}(?:bar|box|buttons?|links?)|social[-_]{0,2}(?:share|links?|bar)|related[-_]{0,2}(?:posts?|articles?|stories|links?)|recommended[-_]{0,2}(?:posts?|articles?)|more[-_]{0,2}stories|read[-_]{0,2}next|newsletter[-_]{0,2}(?:signup|box|form|cta)|subscribe[-_]{0,2}(?:box|form|banner|cta)|comments?[-_]{0,2}(?:section|list|area|box|wrap(?:per)?|container|thread|feed|brief|item|card|footer|header|dialog|modal|form|reply|replies|more|count|panel|drawer|preview)|emoji[-_]{1,2}reactions?(?:[-_]{1,2}(?:list|item|bar|box|wrap(?:per)?|btn))?|reactions?[-_]{1,2}(?:list|bar|box|wrap(?:per)?|container|panel|buttons?)|disqus[-_]{0,2}thread|footer[-_]{0,2}widget|sidebar|promo[-_]{0,2}box|ad[-_]{0,2}slot|advertisement)(?:$|[\s_-])/i;

const NOISE_IMAGE_ATTR_RE =
  /(作者头像|头像|二维码|avatar|head[-_]?img|profile[-_]?pic|author[-_]?photo|author[-_]?img|qrcode|qr[-_]?code|emoji|emoticon|favicon|site[-_]?logo|brand[-_]?logo|badge|spacer|pixel|tracking|1x1|blank\.gif)/i;

const AVATAR_WRAPPER_CLASS_ID_RE =
  /(?:^|[\s_-])(avatars?|user[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|author[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|profile[-_]{0,2}(?:avatar|portrait|pic|photo|icon)|comment(?:er)?[-_]{0,2}(?:author|avatar|portrait|pic|icon)|head[-_]{0,2}img|emojis?|emoticons?|emoji[-_]{1,2}reaction)(?:$|[\s_-])/i;

const COMPACT_PORTRAIT_WRAPPER_RE = /(?:^|[\s_-])portraits?(?:$|[\s_-])/i;
const PORTRAIT_AVATAR_HINT_RE =
  /(?:^|[\s_-])(link|author|user|member|comment|icon|mini|small|thumb|circle|round|badge|byline)(?:$|[\s_-])/i;

// Human-written alt/title/caption text should only be rejected for unambiguous UI chrome labels,
// never for editorial subjects like "Google Pixel 9" or "Eye tracking heatmap".
const NOISE_IMAGE_ALT_RE =
  /(作者头像|头像|二维码|\b(?:author[-_ ]?avatar|head[-_ ]?img|profile[-_ ]?pic(?:ture)?|author[-_ ]?photo|author[-_ ]?img|favicon|site[-_ ]?logo|brand[-_ ]?logo|spacer|tracking[-_ ]?pixel|1x1|blank\.gif)\b)/i;

const NOISE_IMAGE_URL_RE =
  /(\.svg(?:[?#]|$)|\.ico(?:[?#]|$)|wx_fmt=svg|\/avatar\/|\/avatars\/|[-_/](?:avatar[-_]?placeholder|default[-_]?avatar|avatar[-_]?default|user[-_]?avatar|author[-_]?avatar|profile[-_]?avatar)(?:[-_./?#]|$)|gravatar\.com\/avatar|qrcode|qr_code|\/emoji\/|\/emojis\/|pixel\.gif|spacer\.gif|blank\.gif|1x1\.|doubleclick\.net|google-analytics\.com|facebook\.com\/tr)/i;

const NOISE_PARAGRAPH_PATTERNS: RegExp[] = [
  /^(share|tweet|pin|email|print|copy link|subscribe|sign up|log in|sign in|read more|continue reading)\.?$/i,
  /^(follow us on|join our newsletter|subscribe to our newsletter)/i,
  /^(长按识别二维码|扫码关注|点击上方|点击蓝字|阅读原文|往期推荐|往期回顾|更多精彩|点赞|在看|转发|分享收藏)/,
  /^(作者简介|关于作者|本文来源|责任编辑|编辑：|校对：|审核：|排版：|题图来源|图片来源：网络)/,
];

const CJK_CHAR_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/;
const CJK_GLOBAL_RE = /[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]/g;

function resolveHttpUrl(raw: string | null | undefined, baseUrl: string): string | null {
  if (!raw) return null;
  let cleaned = raw.trim().replace(/\\\//g, "/");
  if (!cleaned || cleaned.startsWith("data:") || cleaned.startsWith("blob:") || cleaned.startsWith("javascript:")) {
    return null;
  }
  if (cleaned.startsWith("//")) {
    cleaned = `https:${cleaned}`;
  }
  try {
    const parsed = new URL(cleaned, baseUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return null;
    }
    if (
      parsed.protocol === "http:" &&
      (parsed.hostname.includes("qpic.cn") ||
        parsed.hostname.includes("qlogo.cn") ||
        parsed.hostname.includes("weixin.qq.com"))
    ) {
      parsed.protocol = "https:";
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

function cleanTextWhitespace(raw: string): string {
  // Collapse standard whitespace while preserving CJK tightness
  let text = raw
    .replace(/\u00a0/g, " ")
    .replace(/[\u200b-\u200d\ufeff]/g, "")
    .replace(/\s+/g, " ")
    .trim();
  // Remove accidental single spaces inserted between two CJK characters/punctuation
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  // Run twice for adjacent pairs like "中 文 字"
  text = text.replace(
    /([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef]) ([\u3000-\u303f\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uff00-\uffef])/g,
    "$1$2"
  );
  return text.trim();
}

function decodeHtmlEntitiesMinimal(raw: string): string {
  return raw
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, " ");
}

function cleanFallbackTitle(urlStr: string): string {
  try {
    const u = new URL(urlStr);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    const parts = u.pathname
      .split("/")
      .map((p) => {
        try {
          return decodeURIComponent(p);
        } catch {
          return p;
        }
      })
      .filter((p) => p.length > 0);
    if (parts.length === 0) return host || "Article";
    const last = parts[parts.length - 1].replace(/\.(html?|php|aspx?|jsp)$/i, "");
    const lower = last.toLowerCase();
    if (!last || lower === "index" || lower === "default" || lower === "home") {
      return host || "Article";
    }
    const tokens = last.split(/[-_]+/).filter(Boolean);
    if (tokens.length >= 3) {
      const tail = tokens[tokens.length - 1];
      const isOpaqueHexId = /^[0-9a-f]{6,16}$/i.test(tail) && /\d/.test(tail);
      const isLongNumericId = /^\d{6,}$/.test(tail);
      if (isOpaqueHexId || isLongNumericId) {
        tokens.pop();
      }
    }
    const spaced = tokens.join(" ").replace(/\s+/g, " ").trim();
    if (!spaced) return host || "Article";
    return spaced.charAt(0).toUpperCase() + spaced.slice(1);
  } catch {
    return "Article";
  }
}

function getMetaContent(doc: Document, keys: string[]): string | null {
  const metas = Array.from(doc.querySelectorAll("meta")).filter(
    (meta) => !meta.closest("script, style, noscript, template")
  );
  for (const key of keys) {
    const lower = key.toLowerCase();
    for (const meta of metas) {
      const prop = (meta.getAttribute("property") || "").toLowerCase();
      const name = (meta.getAttribute("name") || "").toLowerCase();
      const itemProp = (meta.getAttribute("itemprop") || "").toLowerCase();
      if (prop === lower || name === lower || itemProp === lower) {
        const content = (meta.getAttribute("content") || "").trim();
        if (content) return cleanTextWhitespace(decodeHtmlEntitiesMinimal(content));
      }
    }
  }
  return null;
}

function normalizeChromaticHexColor(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  const match = /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.exec(trimmed);
  if (!match) return null;
  const hex = match[1].length === 3
    ? match[1].split("").map((ch) => `${ch}${ch}`).join("").toLowerCase()
    : match[1].toLowerCase();
  const r = parseInt(hex.slice(0, 2), 16) / 255;
  const g = parseInt(hex.slice(2, 4), 16) / 255;
  const b = parseInt(hex.slice(4, 6), 16) / 255;
  const maxC = Math.max(r, g, b);
  const minC = Math.min(r, g, b);
  const delta = maxC - minC;
  const saturation = maxC > 0 ? delta / maxC : 0;
  // Skip neutral black/white/gray chrome declarations (e.g. #ffffff, #000000, #16171d)
  if (maxC < 0.12 || saturation < 0.18 || (maxC > 0.92 && saturation < 0.16)) {
    return null;
  }
  return `#${hex}`;
}

function extractChromaticThemeColor(doc: Document): string | null {
  const candidates: string[] = [];
  for (const meta of Array.from(doc.querySelectorAll("meta"))) {
    const name = (meta.getAttribute("name") || "").toLowerCase();
    if (name === "theme-color" || name === "msapplication-tilecolor") {
      const content = (meta.getAttribute("content") || "").trim();
      if (content) candidates.push(content);
    }
  }
  for (const link of Array.from(doc.querySelectorAll('link[rel="mask-icon"]'))) {
    const color = (link.getAttribute("color") || "").trim();
    if (color) candidates.push(color);
  }
  for (const candidate of candidates) {
    const normalized = normalizeChromaticHexColor(candidate);
    if (normalized) return normalized;
  }
  return null;
}

function parseIsoDate(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  // Unix timestamp in seconds (10 digits)
  if (/^\d{10}$/.test(trimmed)) {
    const ms = Number(trimmed) * 1000;
    const d = new Date(ms);
    if (!Number.isNaN(d.getTime())) return d.toISOString();
  }
  const d = new Date(trimmed);
  if (!Number.isNaN(d.getTime()) && d.getUTCFullYear() >= 1990 && d.getUTCFullYear() <= 2100) {
    return d.toISOString();
  }
  return null;
}

function parseIso8601DurationSeconds(raw: string | number | null | undefined): number | null {
  if (typeof raw === "number") {
    return Number.isFinite(raw) && raw > 0 ? Math.round(raw) : null;
  }
  if (!raw || typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (/^\d+(?:\.\d+)?$/.test(trimmed)) {
    const num = Number(trimmed);
    return Number.isFinite(num) && num > 0 ? Math.round(num) : null;
  }
  const match = trimmed.match(/^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?$/i);
  if (!match) return null;
  const days = match[1] ? Number.parseInt(match[1], 10) : 0;
  const hours = match[2] ? Number.parseInt(match[2], 10) : 0;
  const minutes = match[3] ? Number.parseInt(match[3], 10) : 0;
  const seconds = match[4] ? Number.parseFloat(match[4]) : 0;
  const total = Math.round(days * 86400 + hours * 3600 + minutes * 60 + seconds);
  return total > 0 ? total : null;
}

function detectVideoProvider(urlString: string | null | undefined): string | null {
  if (!urlString) return null;
  try {
    const parsed = new URL(urlString);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "vimeo.com" || host.endsWith(".vimeo.com")) return "vimeo";
    if (
      host === "youtube.com" ||
      host.endsWith(".youtube.com") ||
      host === "youtu.be" ||
      host === "youtube-nocookie.com" ||
      host.endsWith(".youtube-nocookie.com")
    ) {
      return "youtube";
    }
    if (host === "dailymotion.com" || host.endsWith(".dailymotion.com")) return "dailymotion";
    if (host === "wistia.com" || host.endsWith(".wistia.com") || host.endsWith(".wistia.net")) return "wistia";
    if (host.endsWith(".brightcove.net")) return "brightcove";
    if (host === "mux.com" || host.endsWith(".mux.com")) return "mux";
    if (host.endsWith(".cloudflarestream.com") || host.endsWith(".videodelivery.net")) return "cloudflare_stream";
    if (/\.(mp4|m3u8|webm|mov|m4v)(?:[?#]|$)/i.test(parsed.pathname)) return "html5";
    return "embed";
  } catch {
    return null;
  }
}

function normalizeVideoEmbedUrl(urlString: string | null | undefined): string | null {
  if (!urlString) return null;
  try {
    const parsed = new URL(urlString);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "youtu.be") {
      const id = parsed.pathname.replace(/^\/+/, "").split("/")[0];
      return id ? `https://www.youtube.com/embed/${encodeURIComponent(id)}` : null;
    }
    if (host === "youtube.com" || host === "m.youtube.com" || host === "youtube-nocookie.com") {
      if (parsed.pathname.startsWith("/embed/")) {
        return parsed.toString();
      }
      const v = parsed.searchParams.get("v");
      if (v) {
        return `https://www.youtube.com/embed/${encodeURIComponent(v)}`;
      }
      const shortsMatch = parsed.pathname.match(/^\/shorts\/([^/?#]+)/);
      if (shortsMatch?.[1]) {
        return `https://www.youtube.com/embed/${encodeURIComponent(shortsMatch[1])}`;
      }
      return null;
    }
    if (host === "player.vimeo.com" && parsed.pathname.includes("/video/")) {
      return parsed.toString();
    }
    if (host === "vimeo.com") {
      const idMatch = parsed.pathname.match(/^\/(?:video\/)?(\d+)/);
      if (idMatch?.[1]) {
        return `https://player.vimeo.com/video/${idMatch[1]}`;
      }
    }
    if (
      host.includes("dailymotion.com") ||
      host.includes("wistia.net") ||
      host.includes("brightcove.net") ||
      host.includes("cloudflarestream.com") ||
      host.includes("videodelivery.net")
    ) {
      return parsed.toString();
    }
    return null;
  } catch {
    return null;
  }
}

function isKnownVideoEmbedUrl(urlString: string): boolean {
  try {
    const parsed = new URL(urlString);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "player.vimeo.com" || host === "vimeo.com") {
      return /\/(?:video\/)?\d+/.test(parsed.pathname);
    }
    if (host === "youtube.com" || host === "youtube-nocookie.com" || host === "m.youtube.com") {
      return parsed.pathname.startsWith("/embed/") || Boolean(parsed.searchParams.get("v"));
    }
    if (host === "youtu.be") {
      return parsed.pathname.replace(/^\/+/, "").length > 0;
    }
    if (
      host.endsWith(".wistia.net") ||
      host.endsWith(".brightcove.net") ||
      host.endsWith(".cloudflarestream.com") ||
      host.endsWith(".videodelivery.net") ||
      (host.includes("dailymotion.com") && parsed.pathname.includes("/embed/"))
    ) {
      return true;
    }
    return false;
  } catch {
    return false;
  }
}

function resolveJsonLdImageUrl(raw: unknown, baseUrl: string): string | null {
  if (!raw) return null;
  if (typeof raw === "string") return resolveHttpUrl(raw, baseUrl);
  if (Array.isArray(raw)) {
    for (const item of raw) {
      const resolved = resolveJsonLdImageUrl(item, baseUrl);
      if (resolved) return resolved;
    }
    return null;
  }
  if (typeof raw === "object") {
    const obj = raw as Record<string, unknown>;
    if (typeof obj.url === "string") return resolveHttpUrl(obj.url, baseUrl);
    if (typeof obj.contentUrl === "string") return resolveHttpUrl(obj.contentUrl, baseUrl);
  }
  return null;
}

function extractJsonLdMetadata(
  doc: Document, baseUrl: string, inspectNode?: (node: Record<string, unknown>) => void,
): JsonLdMetadata {
  const result: JsonLdMetadata = {
    authorNames: [],
    authorAvatarUrl: null,
    authorProfileUrl: null,
    publisherName: null,
    publishedAt: null,
    videoObject: null,
    isAccessibleForFree: null,
    declaredWordCount: null,
  };
  const scripts = Array.from(doc.querySelectorAll('script[type="application/ld+json"]'));
  const seenAuthors = new Set<string>();

  const visitAuthor = (authorNode: unknown): void => {
    if (!authorNode) return;
    if (typeof authorNode === "string") {
      const cleaned = cleanTextWhitespace(authorNode);
      if (cleaned && !seenAuthors.has(cleaned.toLowerCase())) {
        seenAuthors.add(cleaned.toLowerCase());
        result.authorNames.push(cleaned);
      }
      return;
    }
    if (Array.isArray(authorNode)) {
      for (const item of authorNode) visitAuthor(item);
      return;
    }
    if (typeof authorNode === "object") {
      const obj = authorNode as Record<string, unknown>;
      if (typeof obj.name === "string") {
        visitAuthor(obj.name);
      }
      if (!result.authorProfileUrl && typeof obj.url === "string") {
        result.authorProfileUrl = resolveHttpUrl(obj.url, baseUrl);
      }
      if (!result.authorAvatarUrl) {
        const img = obj.image ?? obj.logo;
        if (typeof img === "string") {
          result.authorAvatarUrl = resolveHttpUrl(img, baseUrl);
        } else if (img && typeof img === "object" && typeof (img as Record<string, unknown>).url === "string") {
          result.authorAvatarUrl = resolveHttpUrl((img as Record<string, unknown>).url as string, baseUrl);
        }
      }
    }
  };

  const isVideoObjectType = (rawType: unknown): boolean => {
    if (typeof rawType === "string") return rawType.toLowerCase() === "videoobject";
    if (Array.isArray(rawType)) {
      return rawType.some((t) => typeof t === "string" && t.toLowerCase() === "videoobject");
    }
    return false;
  };

  const isPrimaryArticleType = (rawType: unknown): boolean => {
    const types = Array.isArray(rawType) ? rawType : [rawType];
    return types.some(
      (t) =>
        typeof t === "string" &&
        /^(?:https?:\/\/schema\.org\/)?(?:[a-z]*Article|BlogPosting|WebPage|CreativeWork)$/i.test(t.trim())
    );
  };

  const parseAccessibleForFreeFlag = (value: unknown): boolean | null => {
    if (typeof value === "boolean") return value;
    if (typeof value === "string") {
      const lower = value.trim().toLowerCase();
      if (lower === "false") return false;
      if (lower === "true") return true;
    }
    return null;
  };

  let sawArticleNode = false;
  let articleAccessibleForFree: boolean | null = null;
  let fallbackTypelessAccessibleForFree: boolean | null = null;
  let articleWordCount: number | null = null;
  const visitedNodes = new Set<object>();

  const visitNode = (node: unknown, depth = 0): void => {
    if (!node || depth > 8) return;
    if (Array.isArray(node)) {
      for (const item of node) visitNode(item, depth + 1);
      return;
    }
    if (typeof node !== "object") return;
    if (visitedNodes.has(node)) return;
    visitedNodes.add(node);
    const obj = node as Record<string, unknown>;
    inspectNode?.(obj);
    if (obj["@graph"]) {
      visitNode(obj["@graph"], depth + 1);
    }
    if (obj.mainEntity && typeof obj.mainEntity === "object") {
      visitNode(obj.mainEntity, depth + 1);
    }
    if (obj.mainEntityOfPage && typeof obj.mainEntityOfPage === "object") {
      visitNode(obj.mainEntityOfPage, depth + 1);
    }
    if (obj.video && typeof obj.video === "object") {
      visitNode(obj.video, depth + 1);
    }
    if (isVideoObjectType(obj["@type"]) && !result.videoObject) {
      const embedUrl = typeof obj.embedUrl === "string" ? resolveHttpUrl(obj.embedUrl, baseUrl) : null;
      const contentUrl = typeof obj.contentUrl === "string" ? resolveHttpUrl(obj.contentUrl, baseUrl) : null;
      if (embedUrl || contentUrl) {
        result.videoObject = {
          embedUrl,
          contentUrl,
          thumbnailUrl: resolveJsonLdImageUrl(obj.thumbnailUrl ?? obj.image, baseUrl),
          durationSeconds: parseIso8601DurationSeconds(
            typeof obj.duration === "string" || typeof obj.duration === "number" ? obj.duration : null
          ),
          name: typeof obj.name === "string" ? cleanTextWhitespace(obj.name) || null : null,
          description: typeof obj.description === "string" ? cleanTextWhitespace(obj.description) || null : null,
        };
      }
    }
    if (obj.author) {
      visitAuthor(obj.author);
    }
    if (!result.publisherName && obj.publisher && typeof obj.publisher === "object") {
      const pub = obj.publisher as Record<string, unknown>;
      if (typeof pub.name === "string") {
        const cleaned = cleanTextWhitespace(pub.name);
        if (cleaned) result.publisherName = cleaned;
      }
    }
    if (!result.publishedAt) {
      const dateCandidate =
        (typeof obj.datePublished === "string" && obj.datePublished) ||
        (typeof obj.uploadDate === "string" && obj.uploadDate) ||
        (typeof obj.dateCreated === "string" && obj.dateCreated) ||
        null;
      if (dateCandidate) {
        result.publishedAt = parseIsoDate(dateCandidate);
      }
    }
    // Scope `isAccessibleForFree` to primary Article/NewsArticle/BlogPosting nodes so
    // nested `hasPart` `.emailwall` / `WebPageElement` or unrelated `VideoObject` nodes
    // never misclassify a free article as paywalled (or vice versa).
    const isArticle = isPrimaryArticleType(obj["@type"]);
    if (isArticle) {
      sawArticleNode = true;
    }
    if (typeof obj.isAccessibleForFree !== "undefined") {
      const flag = parseAccessibleForFreeFlag(obj.isAccessibleForFree);
      if (flag !== null) {
        if (isArticle) {
          // Fail closed: an explicit `false` on any primary Article node wins over `true`.
          if (flag === false || articleAccessibleForFree === null) {
            articleAccessibleForFree = flag;
          }
        } else if (obj["@type"] === undefined) {
          if (flag === false || fallbackTypelessAccessibleForFree === null) {
            fallbackTypelessAccessibleForFree = flag;
          }
        }
      }
    }
    if (obj.wordCount !== undefined && obj.wordCount !== null) {
      const parsedWc =
        typeof obj.wordCount === "number"
          ? obj.wordCount
          : typeof obj.wordCount === "string"
            ? Number.parseInt(obj.wordCount.replace(/,/g, ""), 10)
            : Number.NaN;
      if (Number.isFinite(parsedWc) && parsedWc > 0) {
        const rounded = Math.round(parsedWc);
        if (isArticle) {
          articleWordCount = articleWordCount === null ? rounded : Math.max(articleWordCount, rounded);
        } else if (result.declaredWordCount === null) {
          result.declaredWordCount = rounded;
        }
      }
    }
  };

  for (const script of scripts) {
    const raw = (script.textContent || "").trim();
    if (!raw) continue;
    try {
      const parsed = JSON.parse(raw) as unknown;
      visitNode(parsed);
    } catch {
      // Ignore malformed JSON-LD blocks
    }
  }
  result.isAccessibleForFree = sawArticleNode ? articleAccessibleForFree : fallbackTypelessAccessibleForFree;
  if (articleWordCount !== null) {
    result.declaredWordCount = articleWordCount;
  }
  return result;
}

function extractPrimaryHeroVideo(
  doc: Document,
  effectiveUrl: string,
  jsonLdVideo: JsonLdVideoObject | null,
  heroImageUrl: string | null
): HeroVideoMetadata | null {
  const ogVideoSecure = resolveHttpUrl(getMetaContent(doc, ["og:video:secure_url"]), effectiveUrl);
  const ogVideo = resolveHttpUrl(getMetaContent(doc, ["og:video", "og:video:url"]), effectiveUrl);
  const twitterPlayer = resolveHttpUrl(getMetaContent(doc, ["twitter:player"]), effectiveUrl);

  let iframeEmbedUrl: string | null = null;
  let iframeTitle: string | null = null;
  for (const iframe of Array.from(doc.querySelectorAll("iframe"))) {
    if (iframe.getAttribute("aria-hidden") === "true") continue;
    if (iframe.closest("footer, nav, aside")) continue;
    const src = resolveHttpUrl(
      iframe.getAttribute("src") || iframe.getAttribute("data-src") || iframe.getAttribute("data-lazy-src"),
      effectiveUrl
    );
    if (!src) continue;
    if (isKnownVideoEmbedUrl(src)) {
      iframeEmbedUrl = normalizeVideoEmbedUrl(src) || src;
      const rawTitle = iframe.getAttribute("title");
      iframeTitle = rawTitle ? cleanTextWhitespace(rawTitle) || null : null;
      break;
    }
  }

  let html5VideoUrl: string | null = null;
  let html5PosterUrl: string | null = null;
  let html5Duration: number | null = null;
  for (const videoEl of Array.from(doc.querySelectorAll("video"))) {
    if (videoEl.closest("footer, nav, aside")) continue;
    const directSrc = resolveHttpUrl(videoEl.getAttribute("src"), effectiveUrl);
    let sourceSrc: string | null = null;
    if (!directSrc) {
      for (const srcEl of Array.from(videoEl.querySelectorAll("source"))) {
        const candidate = resolveHttpUrl(srcEl.getAttribute("src"), effectiveUrl);
        if (candidate) {
          sourceSrc = candidate;
          break;
        }
      }
    }
    const resolvedSrc = directSrc || sourceSrc;
    if (resolvedSrc) {
      html5VideoUrl = resolvedSrc;
      html5PosterUrl = resolveHttpUrl(videoEl.getAttribute("poster"), effectiveUrl);
      html5Duration = parseIso8601DurationSeconds(videoEl.getAttribute("data-duration"));
      break;
    }
  }

  const rawEmbedCandidate =
    jsonLdVideo?.embedUrl ||
    iframeEmbedUrl ||
    twitterPlayer ||
    normalizeVideoEmbedUrl(ogVideoSecure || ogVideo || jsonLdVideo?.contentUrl);
  const embedUrl = rawEmbedCandidate
    ? normalizeVideoEmbedUrl(rawEmbedCandidate) || rawEmbedCandidate
    : null;

  const directOrEmbedUrl =
    jsonLdVideo?.contentUrl ||
    html5VideoUrl ||
    ogVideoSecure ||
    ogVideo ||
    embedUrl;

  if (!directOrEmbedUrl && !embedUrl) {
    return null;
  }

  const posterUrl = jsonLdVideo?.thumbnailUrl || html5PosterUrl || heroImageUrl || null;
  const durationSeconds = jsonLdVideo?.durationSeconds ?? html5Duration ?? null;
  const provider =
    detectVideoProvider(embedUrl) ||
    detectVideoProvider(directOrEmbedUrl) ||
    (html5VideoUrl ? "html5" : "embed");
  const caption = jsonLdVideo?.name || iframeTitle || null;

  return {
    videoUrl: directOrEmbedUrl || embedUrl!,
    embedUrl,
    posterUrl,
    durationSeconds,
    provider,
    caption,
  };
}

function extractWeChatMetadata(
  rawHtml: string,
  doc: Document,
  baseUrl: string
): {
  nickname: string | null;
  author: string | null;
  avatarUrl: string | null;
  publishedAt: string | null;
  title: string | null;
} {
  let nickname: string | null = null;
  const nickPatterns = [
    /var\s+nickname\s*=\s*htmlDecode\(["']([^"']+)["']\)/,
    /var\s+nickname\s*=\s*["']([^"']+)["']/,
  ];
  for (const re of nickPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const cleaned = cleanTextWhitespace(decodeHtmlEntitiesMinimal(m[1]));
      if (cleaned) {
        nickname = cleaned;
        break;
      }
    }
  }
  if (!nickname) {
    const jsName = doc.querySelector("#js_name");
    if (jsName?.textContent) {
      const cleaned = cleanTextWhitespace(jsName.textContent);
      if (cleaned) nickname = cleaned;
    }
  }

  let author: string | null = null;
  const authorPatterns = [
    /var\s+author\s*=\s*htmlDecode\(["']([^"']+)["']\)/,
    /var\s+author\s*=\s*["']([^"']+)["']/,
  ];
  for (const re of authorPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const cleaned = cleanTextWhitespace(decodeHtmlEntitiesMinimal(m[1]));
      if (cleaned) {
        author = cleaned;
        break;
      }
    }
  }
  if (!author) {
    const jsAuthor = doc.querySelector("#js_author_name");
    if (jsAuthor?.textContent) {
      const cleaned = cleanTextWhitespace(jsAuthor.textContent);
      if (cleaned) author = cleaned;
    }
  }

  let avatarUrl: string | null = null;
  const avatarPatterns = [
    /ori_head_img_url\s*=\s*["'](https?:[^"']+)["']/,
    /round_head_img\s*=\s*["'](https?:[^"']+)["']/,
    /hd_head_img\s*=\s*["'](https?:[^"']+)["']/,
  ];
  for (const re of avatarPatterns) {
    const m = rawHtml.match(re);
    if (m?.[1]) {
      const resolved = resolveHttpUrl(m[1], baseUrl);
      if (resolved) {
        avatarUrl = resolved;
        break;
      }
    }
  }

  let publishedAt: string | null = null;
  const ctMatch = rawHtml.match(/var\s+ct\s*=\s*["']?(\d{10})["']?/);
  if (ctMatch?.[1]) {
    publishedAt = parseIsoDate(ctMatch[1]);
  }

  let title: string | null = null;
  const titleEl = doc.querySelector("#activity-name");
  if (titleEl?.textContent) {
    const cleaned = cleanTextWhitespace(titleEl.textContent);
    if (cleaned) title = cleaned;
  }

  return { nickname, author, avatarUrl, publishedAt, title };
}

function pickBestSrcsetUrl(srcset: string | null | undefined, baseUrl: string): string | null {
  if (!srcset) return null;
  // Split srcset carefully: URLs themselves may contain commas inside CDN transforms (e.g. `f_auto,q_auto`)
  // while candidate boundaries occur after whitespace + descriptor or before `https?://` / `/`
  const rawParts = srcset.split(/,(?=\s*(?:https?:\/\/|\/\/|\/|\.\.?\/))/i);
  let bestUrl: string | null = null;
  let bestScore = -1;
  let order = 0;

  for (const rawPart of rawParts) {
    const trimmed = rawPart.trim();
    if (!trimmed) continue;
    const tokens = trimmed.split(/\s+/);
    const urlToken = tokens[0];
    if (!urlToken) continue;
    const resolved = resolveHttpUrl(urlToken, baseUrl);
    if (!resolved) continue;

    order += 1;
    let score = order;
    const descriptor = tokens[1] || "";
    const widthMatch = /^(\d+)w$/i.exec(descriptor);
    const densityMatch = /^(\d+(?:\.\d+)?)x$/i.exec(descriptor);
    if (widthMatch) {
      score = Number.parseInt(widthMatch[1], 10);
    } else if (densityMatch) {
      score = Math.round(Number.parseFloat(densityMatch[1]) * 1000);
    } else {
      // Fallback: inspect `?width=` / `?w=` (and optional `?dpr=`) query hints when descriptors are absent
      try {
        const u = new URL(resolved);
        const wq = u.searchParams.get("width") || u.searchParams.get("w");
        const dprRaw = u.searchParams.get("dpr");
        const dpr = dprRaw && /^\d+(?:\.\d+)?$/.test(dprRaw) ? Math.min(3, Math.max(1, Number.parseFloat(dprRaw))) : 1;
        if (wq && /^\d+$/.test(wq)) {
          score = Math.round(Number.parseInt(wq, 10) * dpr);
        }
      } catch {
        // Keep positional order score
      }
    }

    if (score >= bestScore) {
      bestScore = score;
      bestUrl = resolved;
    }
  }
  return bestUrl;
}

function resolvePictureSourceUrl(img: Element, baseUrl: string): string | null {
  const parent = img.closest("picture");
  if (!parent) return null;
  const sources = Array.from(parent.querySelectorAll("source"));
  let bestNonAvif: string | null = null;
  let bestNonAvifWidth = -1;
  let fallbackUrl: string | null = null;

  const extractHintWidth = (u: string): number => {
    try {
      const parsed = new URL(u);
      const wq = parsed.searchParams.get("width") || parsed.searchParams.get("w");
      const dprRaw = parsed.searchParams.get("dpr");
      const dpr = dprRaw && /^\d+(?:\.\d+)?$/.test(dprRaw) ? Math.min(3, Math.max(1, Number.parseFloat(dprRaw))) : 1;
      if (wq && /^\d+$/.test(wq)) return Math.round(Number.parseInt(wq, 10) * dpr);
    } catch {
      // ignore
    }
    return 0;
  };

  for (const source of sources) {
    const typeAttr = (source.getAttribute("type") || "").toLowerCase();
    // Note: linkedom's getAttribute() is case-sensitive, and React SSR / DCR often emits camelCase `srcSet`.
    const rawSrcset =
      source.getAttribute("data-srcset") ||
      source.getAttribute("data-srcSet") ||
      source.getAttribute("srcset") ||
      source.getAttribute("srcSet");
    const resolved = pickBestSrcsetUrl(rawSrcset, baseUrl);
    if (!resolved) continue;
    // Prefer universally decodable JPEG/PNG/WebP over AVIF when both are offered
    if (!typeAttr.includes("avif") && !/\.avif(?:[?#]|$)/i.test(resolved)) {
      const w = extractHintWidth(resolved);
      if (!bestNonAvif || w > bestNonAvifWidth) {
        bestNonAvif = resolved;
        bestNonAvifWidth = w;
      }
    } else if (!fallbackUrl) {
      fallbackUrl = resolved;
    }
  }
  return bestNonAvif || fallbackUrl;
}

function resolveImgElementSrc(img: Element, baseUrl: string): string | null {
  // 1. Explicit lazy-loaded full-res attributes take priority (WeChat, WordPress, Substack, etc.)
  const lazyCandidates = [
    img.getAttribute("data-src"),
    img.getAttribute("data-original"),
    img.getAttribute("data-lazy-src"),
    img.getAttribute("data-actualsrc"),
    img.getAttribute("data-url"),
  ];
  for (const candidate of lazyCandidates) {
    const resolved = resolveHttpUrl(candidate, baseUrl);
    if (resolved) return resolved;
  }

  // 2. Responsive <picture><source srcset/srcSet=...> and <img srcset/srcSet=...> outperform low-res fallback <img src>
  const fromPicture = resolvePictureSourceUrl(img, baseUrl);
  if (fromPicture) return fromPicture;

  const fromImgSrcset = pickBestSrcsetUrl(
    img.getAttribute("data-srcset") ||
      img.getAttribute("data-srcSet") ||
      img.getAttribute("srcset") ||
      img.getAttribute("srcSet"),
    baseUrl
  );
  if (fromImgSrcset) return fromImgSrcset;

  // 3. Plain <img src> fallback
  return resolveHttpUrl(img.getAttribute("src"), baseUrl);
}

function samePublisherMediaHost(hostA: string, hostB: string): boolean {
  if (!hostA || !hostB) return false;
  if (hostA === hostB) return true;
  const apexA = registrableHostForAuthorLink(hostA);
  const apexB = registrableHostForAuthorLink(hostB);
  if (!apexA || apexA !== apexB) return false;
  return !isSharedHostingApexHost(apexA);
}

function normalizedEditorialAssetParts(urlString: string): {
  host: string;
  pathStem: string;
  hasImageExtension: boolean;
  hasQueryAssetSelector: boolean;
} | null {
  try {
    const u = new URL(urlString);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    const parts = u.pathname.replace(/\/+$/, "").split("/").filter(Boolean);
    if (parts.length === 0) return null;
    const rawLast = parts[parts.length - 1];
    const hasImageExtension = /\.(?:avif|gif|jpe?g|png|webp)$/i.test(rawLast);
    const hasQueryAssetSelector = ["asset", "id", "src", "url"].some((key) => u.searchParams.has(key));
    const filename = rawLast
      .replace(/\.[a-z0-9]{2,5}$/i, "")
      .replace(/[-_](facebookjumbo|superjumbo|articlelarge|jumbo|mediumthreebytwo\d*|square\d*|thumb\w*|master\d*|video\w*|og|social|card|hero|large|medium|small|w\d+)$/i, "");
    if (!filename) return null;
    const dir = parts.slice(0, -1).join("/");
    return {
      host,
      pathStem: (dir ? `${dir}/${filename}` : filename).toLowerCase(),
      hasImageExtension,
      hasQueryAssetSelector,
    };
  } catch {
    return null;
  }
}

function extractOpaqueMediaId(urlString: string): { host: string; mediaId: string } | null {
  try {
    const u = new URL(urlString);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    const segments = u.pathname.split("/").filter(Boolean);
    for (const seg of segments) {
      const clean = seg.replace(/\.[a-z0-9]{2,5}$/i, "").toLowerCase();
      // Match SHA/MD5 content hashes (>= 16 hex chars) or standard UUIDs
      if (
        /^[0-9a-f]{16,64}$/.test(clean) ||
        /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(clean)
      ) {
        return { host, mediaId: clean };
      }
    }
    return null;
  } catch {
    return null;
  }
}

function imagesMatchEditorialAsset(urlA: string, urlB: string): boolean {
  const keyA = normalizeImageLookupKey(urlA);
  const keyB = normalizeImageLookupKey(urlB);
  if (urlA === urlB) return true;
  const renditionA = figureRenditionKey(urlA);
  if (renditionA !== null && renditionA === figureRenditionKey(urlB)) return true;
  // A shared endpoint is not proof that its query-selected images match.
  if (keyA.split("?")[0] === keyB.split("?")[0]) return false;
  // Filename heuristics would collapse unrelated files behind the same optimizer.
  if (keyA.includes("?url=") || keyB.includes("?url=")) return false;
  const partsA = normalizedEditorialAssetParts(urlA);
  const partsB = normalizedEditorialAssetParts(urlB);
  if (partsA && partsB && partsA.pathStem === partsB.pathStem) {
    if (partsA.host === partsB.host) return true;
    // Sibling publisher CDN subdomains serving the exact same file path (e.g. og:image on public
    // feed CDN vs in-body hotlink-protected CDN) represent the same editorial image asset.
    if (
      samePublisherMediaHost(partsA.host, partsB.host) &&
      partsA.hasImageExtension &&
      partsB.hasImageExtension &&
      !partsA.hasQueryAssetSelector &&
      !partsB.hasQueryAssetSelector &&
      (partsA.pathStem.includes("/") || partsA.pathStem.length >= 12)
    ) {
      return true;
    }
  }
  // Same-publisher CDN crop variants sharing an opaque content hash or UUID (e.g. /img/media/<sha1>/<crop>/master/...)
  const idA = extractOpaqueMediaId(urlA);
  const idB = extractOpaqueMediaId(urlB);
  return Boolean(idA && idB && samePublisherMediaHost(idA.host, idB.host) && idA.mediaId === idB.mediaId);
}

const SOCIAL_SHARE_CARD_URL_RE =
  /(?:^https?:\/\/opengraph\.|\/(?:og[-_]?image|social[-_]?card|share[-_]?card|twitter[-_]?card)(?:\/|\.|$)|[-_/](?:site[-_]?)?logo(?:[-_.]|$))/i;

function isLikelySocialShareCardUrl(urlString: string): boolean {
  return NOISE_IMAGE_URL_RE.test(urlString) || SOCIAL_SHARE_CARD_URL_RE.test(urlString);
}

function hasSocialOverlayWatermark(urlString: string): boolean {
  try {
    const u = new URL(urlString);
    const keys = Array.from(u.searchParams.keys()).map((k) => k.toLowerCase());
    return (
      keys.some((k) => k.startsWith("overlay-")) ||
      /facebookjumbo/i.test(u.pathname)
    );
  } catch {
    return false;
  }
}

function hasCroppedThumbnailTransform(urlString: string): boolean {
  return /(?:^|[/?&_-])(?:thumbnail|crop)\/!?\d+x\d+/i.test(urlString);
}

function choosePreferredHeroUrl(domUrl: string, ogHeroUrl: string): string {
  if (!domUrl) return ogHeroUrl;
  if (hasSocialOverlayWatermark(ogHeroUrl) || isLikelySocialShareCardUrl(ogHeroUrl)) {
    return domUrl;
  }
  try {
    const domHost = new URL(domUrl).hostname.toLowerCase().replace(/^www\./, "");
    const ogHost = new URL(ogHeroUrl).hostname.toLowerCase().replace(/^www\./, "");
    // When og:image lives on a sibling public subdomain while the in-DOM <img> sits on another
    // subdomain (often hotlink-Referer gated or banner-cropped), prefer the clean uncropped og:image.
    if (
      domHost !== ogHost &&
      samePublisherMediaHost(domHost, ogHost) &&
      !hasTinyThumbnailUrlHint(ogHeroUrl) &&
      (!hasCroppedThumbnailTransform(ogHeroUrl) || hasCroppedThumbnailTransform(domUrl))
    ) {
      return ogHeroUrl;
    }
  } catch {
    // Fall through to DOM URL
  }
  return domUrl;
}

function hasTinyInlineStyleDimension(styleAttr: string | null | undefined, maxPx = 48): boolean {
  if (!styleAttr) return false;
  const re = /(?:^|;)\s*(?:--size|(?:max-)?width|(?:max-)?height)\s*:\s*(\d+(?:\.\d+)?)\s*px\b/gi;
  let match: RegExpExecArray | null;
  while ((match = re.exec(styleAttr)) !== null) {
    const px = Number.parseFloat(match[1]);
    if (Number.isFinite(px) && px > 0 && px <= maxPx) {
      return true;
    }
  }
  return false;
}

function hasTinyThumbnailUrlHint(urlString: string): boolean {
  const pathCropMatch = /(?:thumbnail|crop|resize)\/!?(\d+)x(\d+)(?:[a-z]?)(?:[/?&#_-]|$)/i.exec(urlString);
  if (pathCropMatch) {
    const w = Number.parseInt(pathCropMatch[1], 10);
    const h = Number.parseInt(pathCropMatch[2], 10);
    if (w > 0 && w <= 48 && h > 0 && h <= 48) {
      return true;
    }
  }
  try {
    const u = new URL(urlString);
    const wParam = u.searchParams.get("w") || u.searchParams.get("width");
    const hParam = u.searchParams.get("h") || u.searchParams.get("height");
    if (wParam && hParam && /^\d+$/.test(wParam) && /^\d+$/.test(hParam)) {
      const w = Number.parseInt(wParam, 10);
      const h = Number.parseInt(hParam, 10);
      if (w > 0 && w <= 48 && h > 0 && h <= 48) {
        return true;
      }
    }
  } catch {
    // Ignore malformed URLs
  }
  return false;
}

function isInsideTinyAvatarOrIconWrapper(img: Element, hasLargeExplicitDimension: boolean): boolean {
  let cur: Element | null = img.parentElement;
  for (let depth = 0; cur && depth < 3; depth += 1, cur = cur.parentElement) {
    const tag = cur.tagName.toLowerCase();
    if (tag === "article" || tag === "main" || tag === "body" || tag === "html") {
      break;
    }
    const textLen = (cur.textContent || "").trim().length;
    if (tag !== "figure" && textLen <= 80 && hasTinyInlineStyleDimension(cur.getAttribute("style"), 48)) {
      return true;
    }
    // Never strip editorial <figure> portraits or images with explicit large editorial dimensions (>128px)
    // based purely on wrapper class heuristics.
    if (hasLargeExplicitDimension || tag === "figure" || Boolean(cur.querySelector("figcaption"))) {
      continue;
    }
    const classAndId = `${cur.getAttribute("class") || ""} ${cur.getAttribute("id") || ""}`.trim();
    if (!classAndId || textLen > 80) continue;
    if (AVATAR_WRAPPER_CLASS_ID_RE.test(classAndId)) {
      return true;
    }
    if (
      textLen <= 40 &&
      COMPACT_PORTRAIT_WRAPPER_RE.test(classAndId) &&
      (hasTinyInlineStyleDimension(cur.getAttribute("style"), 64) ||
        Boolean(img.closest("a")) ||
        PORTRAIT_AVATAR_HINT_RE.test(classAndId))
    ) {
      return true;
    }
  }
  return false;
}

function isNoiseImage(img: Element, resolvedUrl: string): boolean {
  if (NOISE_IMAGE_URL_RE.test(resolvedUrl)) return true;
  if (hasTinyThumbnailUrlHint(resolvedUrl)) return true;

  const alt = img.getAttribute("alt") || "";
  const cls = img.getAttribute("class") || "";
  const id = img.getAttribute("id") || "";
  const title = img.getAttribute("title") || "";
  if (NOISE_IMAGE_ATTR_RE.test(`${cls} ${id}`)) return true;
  if (NOISE_IMAGE_ALT_RE.test(`${alt} ${title}`)) return true;
  if (hasTinyInlineStyleDimension(img.getAttribute("style"), 48)) return true;

  const wAttr = img.getAttribute("width") || img.getAttribute("data-w");
  const hAttr = img.getAttribute("height") || img.getAttribute("data-h");
  const w = wAttr ? Number.parseInt(wAttr, 10) : Number.NaN;
  const h = hAttr ? Number.parseInt(hAttr, 10) : Number.NaN;
  if ((!Number.isNaN(w) && w > 0 && w <= 48) || (!Number.isNaN(h) && h > 0 && h <= 48)) {
    return true;
  }
  const hasLargeExplicitDimension =
    (!Number.isNaN(w) && w > 128) || (!Number.isNaN(h) && h > 128);

  if (isInsideTinyAvatarOrIconWrapper(img, hasLargeExplicitDimension)) {
    return true;
  }

  return false;
}

function containsPrimaryArticleStructure(el: Element): boolean {
  const tag = el.tagName.toLowerCase();
  if (tag === "article" || tag === "main" || (el.getAttribute("role") || "").toLowerCase() === "main") {
    return true;
  }
  if (el.querySelector("main, [role='main'], h1")) {
    return true;
  }
  for (const nestedArticle of Array.from(el.querySelectorAll("article"))) {
    const nestedClassId = `${nestedArticle.getAttribute("class") || ""} ${nestedArticle.getAttribute("id") || ""}`.trim();
    if (!/(?:^|[\s_-])comments?(?:$|[\s_-])/i.test(nestedClassId)) {
      return true;
    }
  }
  return false;
}

function isInsideNoiseAncestor(el: Element): boolean {
  let cur: Element | null = el.parentElement;
  while (cur) {
    const tag = cur.tagName.toLowerCase();
    if (
      tag === "nav" ||
      tag === "footer" ||
      tag === "aside" ||
      tag === "template" ||
      tag === "noscript"
    ) {
      return true;
    }
    const role = (cur.getAttribute("role") || "").toLowerCase();
    if (role === "navigation" || role === "contentinfo" || role === "complementary") {
      return true;
    }
    if ((cur.getAttribute("aria-hidden") || "").toLowerCase() === "true") {
      return true;
    }
    const classAndId = `${cur.getAttribute("class") || ""} ${cur.getAttribute("id") || ""}`.trim();
    if (classAndId && cur.id !== "js_content" && !containsPrimaryArticleStructure(cur)) {
      if (COMMENT_WIDGET_CLASS_ID_RE.test(classAndId)) {
        return true;
      }
      if (NOISE_CLASS_ID_RE.test(classAndId)) {
        const textLen = (cur.textContent || "").trim().length;
        if (textLen < 1200) {
          return true;
        }
      }
    }
    cur = cur.parentElement;
  }
  return false;
}

/**
 * Signal-driven DOM hero detection (ZERO CSS-class whitelist, ZERO domain whitelist):
 * Proves that `heroUrl` (from og:image / twitter:image) is an actual visible editorial photograph
 * rendered inside the document's non-noise DOM — even on CSS-in-JS / Tailwind / React sites whose
 * lead `<figure>` sits outside Readability's extracted body container.
 * Also prefers the clean un-watermarked DOM image URL over social-share overlay variants,
 * while retaining clean public og:image URLs when matched across sibling publisher CDN subdomains.
 */
function findEditorialHeroInDom(
  doc: Document,
  heroUrl: string,
  baseUrl: string
): { mediaUrl: string; caption: string } | null {
  const imgs = Array.from(doc.querySelectorAll("img"));
  for (const img of imgs) {
    if (isInsideNoiseAncestor(img)) continue;
    const resolved = resolveImgElementSrc(img, baseUrl);
    const rawSrc = resolveHttpUrl(img.getAttribute("src"), baseUrl);
    const candidates = [resolved, rawSrc].filter((u): u is string => Boolean(u));
    if (candidates.length === 0) continue;

    const primaryUrl = candidates[0];
    if (isNoiseImage(img, primaryUrl)) continue;

    if (candidates.some((c) => imagesMatchEditorialAsset(c, heroUrl))) {
      const figure = img.closest("figure");
      const figcaption = figure?.querySelector("figcaption");
      const caption = figcaption?.textContent ? cleanTextWhitespace(figcaption.textContent) : "";
      const preferredUrl = choosePreferredHeroUrl(primaryUrl, heroUrl);
      return {
        mediaUrl: preferredUrl,
        caption,
      };
    }
  }
  return null;
}

function countRawEditorialImages(scanDoc: Document, baseUrl: string): number {
  const seen = new Set<string>();
  for (const img of Array.from(scanDoc.querySelectorAll("img"))) {
    if (img.closest(NOISE_CONTAINER_SELECTOR) || isInsideNoiseAncestor(img)) continue;
    const resolved = resolveImgElementSrc(img, baseUrl);
    if (!resolved || isNoiseImage(img, resolved)) continue;
    seen.add(figureRenditionKey(resolved) ?? resolved);
  }
  return seen.size;
}

function normalizeLazyImagesAndStripNoise(root: Document | Element, baseUrl: string): void {
  // Article charts are external documents, not images or in-reader code.
  // Convert supported embeds to ordinary links before the extractors see them.
  for (const frame of root.querySelectorAll("iframe[src], iframe[data-src], iframe[data-lazy-src]")) {
    const raw = frame.getAttribute("src") || frame.getAttribute("data-src") || frame.getAttribute("data-lazy-src");
    const href = sanitizeLinkHref(raw, baseUrl);
    const url = href ? new URL(href) : null;
    const isDatawrapper = url?.origin === "https://datawrapper.dwcdn.net"
      && !url.username && !url.password && /^\/[A-Za-z0-9]+(?:\/[0-9]+)?\/?$/.test(url.pathname);
    if (!isDatawrapper) {
      if (frame.getAttribute("aria-label")?.trim().toLowerCase() === "table") frame.remove();
      continue;
    }
    if (frame.hasAttribute("hidden") || frame.getAttribute("aria-hidden") === "true") {
      frame.remove();
      continue;
    }
    const doc = frame.ownerDocument;
    if (!doc || !url) continue;
    const row = doc.createElement("p");
    const link = doc.createElement("a");
    link.setAttribute("href", url.origin + url.pathname);
    const label = cleanTextWhitespace(frame.getAttribute("title") || "");
    link.textContent = label ? `${label} (view original)` : "View original chart or table";
    row.append(link);
    frame.replaceWith(row);
  }

  // A publisher may wrap the first letter separately for drop-cap styling. When that
  // is a single letter directly followed by the rest of its word, keep them in one
  // text node before the extractor turns the two inline runs into separate words.
  for (const cap of Array.from(root.querySelectorAll("p > span.dropcap, p > strong > span.dropcap"))) {
    const initial = cap.textContent ?? "";
    const wrapper = cap.parentElement;
    const start = wrapper?.tagName === "STRONG" && wrapper.childNodes.length === 1 ? wrapper : cap;
    if (cap.childNodes.length !== 1 || cap.firstChild?.nodeType !== 3 ||
        !/^[A-Z]$/.test(initial) || start.parentElement?.tagName !== "P") continue;
    let first = start.parentElement.firstChild;
    while (first?.nodeType === 3 && !first.textContent?.trim()) first = first.nextSibling;
    if (first !== start) continue;

    const next = start.nextSibling;
    const inline = next?.nodeType === 1 ? next as Element : null;
    // Only unadorned inline wrappers or the known editorial emphasis class are safe.
    // Never move the visible letter into hidden, interactive, or styled content.
    if (inline && (inline.tagName !== "SPAN" ||
        [...inline.attributes].some(({ name, value }) => name !== "class" || value !== "bolded"))) continue;
    const suffix = inline ? inline.firstChild : next;
    if (suffix?.nodeType !== 3 || !/^[a-z]/.test(suffix.textContent ?? "")) continue;
    suffix.textContent = initial + suffix.textContent;
    start.remove();
  }

  // 1. Promote lazy image attributes and preferred non-AVIF <picture> sources to `src` before Defuddle/Readability
  const imgs = Array.from(root.querySelectorAll("img"));
  for (const img of imgs) {
    const resolved = resolveImgElementSrc(img, baseUrl);
    if (!resolved || isNoiseImage(img, resolved)) {
      img.remove();
      continue;
    }
    img.setAttribute("src", resolved);
    img.removeAttribute("srcset");
    img.removeAttribute("srcSet");
    const picture = img.closest("picture");
    if (picture) {
      for (const sourceEl of Array.from(picture.querySelectorAll("source"))) {
        sourceEl.remove();
      }
    }
  }

  // 2. Remove obvious non-article containers
  for (const el of Array.from(root.querySelectorAll(NOISE_CONTAINER_SELECTOR))) {
    el.remove();
  }

  // 3. Remove author-bio, qrcode, related-posts, inline comments/reactions, and share widgets by class/id
  const candidates = Array.from(root.querySelectorAll("div, section, aside, ul, ol, p, figure"));
  for (const el of candidates) {
    if (el.id === "js_content" || el.closest("pre, code") || containsPrimaryArticleStructure(el)) {
      continue;
    }
    const classAndId = `${el.getAttribute("class") || ""} ${el.getAttribute("id") || ""}`.trim();
    if (!classAndId) continue;
    if (COMMENT_WIDGET_CLASS_ID_RE.test(classAndId)) {
      el.remove();
      continue;
    }
    if (NOISE_CLASS_ID_RE.test(classAndId)) {
      // Never accidentally delete the main article body container itself
      const textLen = (el.textContent || "").trim().length;
      if (textLen < 1200) {
        el.remove();
      }
    }
  }
}

function isNoiseParagraph(text: string): boolean {
  const trimmed = text.trim();
  if (!trimmed) return true;
  if (trimmed.length <= 2 && !CJK_CHAR_RE.test(trimmed)) return true;
  for (const re of NOISE_PARAGRAPH_PATTERNS) {
    if (re.test(trimmed)) return true;
  }
  return false;
}

function escapeMarkdownImageAlt(raw: string): string {
  return raw.replace(/\r?\n/g, " ").replace(/([[\]\\])/g, "\\$1").trim();
}

function convertArticleHtmlToFilteredBlocks(
  articleHtml: string,
  baseUrl: string,
  figureCaptions: Map<string, FigureCaptionEntry>,
  tightenCjk: boolean
): RawBlock[] {
  const doc = htmlToCanonicalMarkdown(articleHtml, baseUrl, {
    figureCaptions,
    tightenCjkSpacing: tightenCjk,
  });

  const blocks: RawBlock[] = [];
  const seenImageKeys = new Set<string>();

  for (let idx = 0; idx < doc.blocks.length; idx += 1) {
    const b = doc.blocks[idx];
    const sb = doc.sidecar.blocks[idx];

    if (b.block_type === "image" || b.block_type === "cover") {
      if (!b.media_ref || NOISE_IMAGE_URL_RE.test(b.media_ref)) continue;
      const key = figureRenditionKey(b.media_ref) ?? b.media_ref;
      if (seenImageKeys.has(key)) continue;
      seenImageKeys.add(key);

      const cleanedCaption = cleanTextWhitespace(b.plain_text || "");
      const safeCaption =
        cleanedCaption && !NOISE_IMAGE_ALT_RE.test(cleanedCaption) && cleanedCaption.length <= 240
          ? cleanedCaption
          : "";
      blocks.push({
        block_type: b.block_type,
        level: null,
        plain_text: safeCaption,
        media_ref: b.media_ref,
        rich_spans: [],
        alt: sb?.alt ?? null,
        md_fragment: `![${escapeMarkdownImageAlt(safeCaption)}](${b.media_ref})`,
      });
      continue;
    }

    if (b.block_type === "divider") {
      if (blocks.length > 0 && blocks[blocks.length - 1].block_type !== "divider") {
        blocks.push({
          block_type: "divider",
          level: null,
          plain_text: "",
          media_ref: null,
          rich_spans: [],
          md_fragment: "---",
        });
      }
      continue;
    }

    if (b.block_type === "code" || b.block_type === "formula" || b.block_type === "table") {
      if (!b.plain_text.trim()) continue;
      blocks.push({
        block_type: b.block_type,
        level: b.level,
        plain_text: b.plain_text,
        media_ref: null,
        rich_spans: b.rich_spans,
        media_meta: b.media_meta ?? null,
        md_fragment: b.md_fragment,
      });
      continue;
    }

    const cleanedText = cleanTextWhitespace(b.plain_text);
    if (!cleanedText || isNoiseParagraph(cleanedText)) continue;

    blocks.push({
      block_type: b.block_type,
      level: b.level,
      plain_text: b.plain_text.trim(),
      media_ref: b.media_ref,
      rich_spans: b.rich_spans,
      media_meta: b.media_meta ?? null,
      md_fragment: b.md_fragment,
    });
  }

  return blocks;
}

function finalizeCanonicalMarkdownBlocks(
  finalRawBlocks: RawBlock[],
  effectiveUrl: string
): {
  markdownBody: string;
  contentSha256: string;
  sidecar: MarkdownSidecar;
  blocks: ExtractedBlock[];
} {
  if (finalRawBlocks.length === 0) {
    const emptySha = sha256HexSync("");
    return {
      markdownBody: "",
      contentSha256: emptySha,
      sidecar: {
        schema_version: MARKDOWN_V1_SCHEMA_VERSION,
        content_format: MARKDOWN_V1_CONTENT_FORMAT,
        dialect: MARKDOWN_V1_DIALECT,
        offset_encoding: MARKDOWN_V1_OFFSET_ENCODING,
        content_sha256: emptySha,
        blocks: [],
      },
      blocks: [],
    };
  }

  const fragments: Array<{ block_type: MarkdownBlockType; md_fragment: string }> = [];
  const draftSidecarBlocks: MarkdownSidecarBlock[] = [];

  for (let idx = 0; idx < finalRawBlocks.length; idx += 1) {
    const raw = finalRawBlocks[idx];
    let mdFragment = "";
    let mediaMeta: Record<string, unknown> | null = raw.media_meta ? { ...raw.media_meta } : null;

    if ((raw.block_type === "cover" || raw.block_type === "image") && raw.media_ref) {
      mdFragment = `![${escapeMarkdownImageAlt(raw.plain_text || "")}](${raw.media_ref})`;
    } else if (raw.block_type === "video") {
      mediaMeta = {
        ...(mediaMeta || {}),
        ...(raw.video_url ? { video_url: raw.video_url } : {}),
        ...(raw.embed_url ? { embed_url: raw.embed_url } : {}),
        ...(raw.media_ref ? { poster: raw.media_ref, image_url: raw.media_ref } : {}),
        ...(raw.duration_seconds !== undefined && raw.duration_seconds !== null
          ? { duration_seconds: raw.duration_seconds }
          : {}),
        ...(raw.provider ? { provider: raw.provider } : {}),
      };
      if (raw.media_ref) {
        mdFragment = `![${escapeMarkdownImageAlt(raw.plain_text || "Video")}](${raw.media_ref})`;
      } else if (raw.embed_url || raw.video_url) {
        const label = (raw.plain_text || "Video").replace(/\\/g, "\\\\").replace(/([[\]])/g, "\\$1");
        mdFragment = `[${label}](${raw.embed_url || raw.video_url})`;
      } else {
        mdFragment = `> ${(raw.plain_text || "Video").replace(/\r?\n+/g, " ")}`;
      }
    } else if (raw.block_type === "divider") {
      mdFragment = "---";
    } else if (raw.md_fragment && raw.md_fragment.trim().length > 0) {
      mdFragment =
        raw.block_type === "list_item"
          ? raw.md_fragment.replace(/^\r?\n+/, "").trimEnd()
          : raw.md_fragment.trim();
    } else {
      mdFragment = raw.plain_text.replace(/\r?\n+/g, " ").trim();
    }

    if (!mdFragment) continue;

    const position = fragments.length;
    fragments.push({ block_type: raw.block_type, md_fragment: mdFragment });

    const sidecarEntry: MarkdownSidecarBlock = {
      locator_id: "",
      position,
      block_type: raw.block_type,
    };
    if (raw.level !== null) sidecarEntry.level = raw.level;
    if (raw.media_ref) sidecarEntry.media_ref = raw.media_ref;
    if (raw.block_type === "cover" || raw.block_type === "image" || raw.block_type === "video") {
      sidecarEntry.caption = raw.plain_text;
    }
    if (raw.alt) sidecarEntry.alt = raw.alt;
    if (mediaMeta && Object.keys(mediaMeta).length > 0) {
      sidecarEntry.media_meta = mediaMeta;
    }
    draftSidecarBlocks.push(sidecarEntry);
  }

  const markdownBody = joinMarkdownFragments(fragments);
  const contentSha256 = sha256HexSync(markdownBody);
  const draftSidecar: MarkdownSidecar = {
    schema_version: MARKDOWN_V1_SCHEMA_VERSION,
    content_format: MARKDOWN_V1_CONTENT_FORMAT,
    dialect: MARKDOWN_V1_DIALECT,
    offset_encoding: MARKDOWN_V1_OFFSET_ENCODING,
    content_sha256: contentSha256,
    blocks: draftSidecarBlocks,
  };

  const canonical = parseMarkdownToCanonicalDocument(markdownBody, draftSidecar, {
    baseUrl: effectiveUrl,
  });

  const blocks: ExtractedBlock[] = canonical.blocks.map((b) => {
    const out: ExtractedBlock = {
      locator_id: b.locator_id,
      position: b.position,
      block_type: b.block_type,
      level: b.level,
      plain_text: b.plain_text,
      media_ref: b.media_ref,
      ...(b.rich_spans.length > 0 ? { rich_spans: b.rich_spans } : {}),
      ...(b.media_meta ? { media_meta: b.media_meta } : {}),
    };
    if (b.block_type === "video") {
      out.type = "video";
      out.text = b.plain_text;
      out.image_url = b.image_url ?? b.media_ref;
      out.poster = b.poster ?? b.media_ref;
      out.video_url = b.video_url ?? null;
      out.embed_url = b.embed_url ?? null;
      out.duration_seconds = b.duration_seconds ?? null;
      out.provider = b.provider ?? null;
    }
    return out;
  });

  return {
    markdownBody: canonical.markdown_body,
    contentSha256: canonical.content_sha256,
    sidecar: canonical.sidecar,
    blocks,
  };
}

async function computeBlockLocator(position: number, plainText: string): Promise<string> {
  const normalized = plainText.trim().split(/\s+/).filter(Boolean).join(" ");
  const bytes = new TextEncoder().encode(normalized);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  const view = new Uint8Array(digest);
  const hex = Array.from(view.slice(0, 4))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
  return `blk_v1_${String(position).padStart(4, "0")}_${hex}`;
}

export function countEffectiveWords(blocks: Array<{ block_type: string; plain_text: string }>): number {
  let effectiveWords = 0;
  for (const b of blocks) {
    if (
      b.block_type === "image" ||
      b.block_type === "cover" ||
      b.block_type === "video" ||
      b.block_type === "divider"
    ) {
      continue;
    }
    const text = b.plain_text;
    const cjkCount = (text.match(CJK_GLOBAL_RE) || []).length;
    const nonCjk = text.replace(CJK_GLOBAL_RE, " ");
    const latinWords = nonCjk.trim().split(/\s+/).filter(Boolean).length;
    effectiveWords += latinWords + Math.ceil(cjkCount / 2);
  }
  return effectiveWords;
}

// Reconcile the publisher's wordCount against text actually retained in the reader.
// This never changes the prose word count, minimum reading length or access policy.
function retainedCaptionWords(blocks: ExtractedBlock[], figures: Map<string, FigureCaptionEntry>): number {
  if (!figures.size) return 0;
  const seen = new Set(blocks.filter(b => b.block_type !== "image" && b.block_type !== "cover")
    .map(b => cleanTextWhitespace(b.plain_text).toLowerCase()));
  const captions: Array<{ block_type: string; plain_text: string }> = [];
  for (const block of blocks) {
    if (block.block_type !== "image" || !block.media_ref || !block.plain_text) continue;
    const original = figures.get(block.media_ref)?.caption;
    const text = cleanTextWhitespace(block.plain_text);
    if (!original || !text || text !== cleanTextWhitespace(original) || seen.has(text.toLowerCase())) continue;
    seen.add(text.toLowerCase());
    captions.push({ block_type: "paragraph", plain_text: text });
  }
  return countEffectiveWords(captions);
}

function estimateReadingMinutes(blocks: RawBlock[]): number {
  return Math.max(1, Math.ceil(countEffectiveWords(blocks) / 225));
}

function computeQualitySignals(
  rawImgCount: number,
  blocks: Array<{
    block_type: string;
    plain_text: string;
    media_ref?: string | null;
    image_url?: string | null;
    poster?: string | null;
  }>,
  heroImageUrl: string | null
): ExtractionQualitySignals {
  const extractedImageCount = blocks.filter(
    (b) =>
      b.block_type === "image" ||
      b.block_type === "cover" ||
      (b.block_type === "video" && Boolean(b.media_ref || b.image_url || b.poster))
  ).length;
  const hasCoverImage =
    Boolean(heroImageUrl) ||
    blocks.some(
      (b) =>
        b.block_type === "cover" ||
        (b.block_type === "video" && Boolean(b.media_ref || b.image_url || b.poster))
    );
  const wordCount = countEffectiveWords(blocks);
  const imageRetentionRatio =
    rawImgCount > 0 ? Number(Math.min(1, extractedImageCount / rawImgCount).toFixed(3)) : 1;
  return {
    raw_img_count: rawImgCount,
    extracted_image_count: extractedImageCount,
    has_cover_image: hasCoverImage,
    word_count: wordCount,
    image_retention_ratio: imageRetentionRatio,
  };
}

function hasSufficientExtractedProse(blocks: RawBlock[]): boolean {
  const proseBlocks = blocks.filter(
    (b) =>
      b.block_type === "paragraph" ||
      b.block_type === "blockquote" ||
      b.block_type === "list_item" ||
      b.block_type === "code" ||
      b.block_type === "table" ||
      b.block_type === "formula"
  );
  const words = countEffectiveWords(blocks);
  return (proseBlocks.length >= 2 && words >= 25) || (proseBlocks.length >= 1 && words >= 35);
}

const HIDDEN_PROSE_TAGS = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE"]);

function extractVisibleElementText(root: Element | null | undefined, excludeFormAndChrome = false): string {
  if (!root) return "";
  const parts: string[] = [];
  const walk = (node: Node): void => {
    if (node.nodeType === 3) {
      const value = node.nodeValue;
      if (value && value.trim()) parts.push(value);
      return;
    }
    if (node.nodeType !== 1) return;
    const el = node as Element;
    const tag = el.tagName.toUpperCase();
    if (HIDDEN_PROSE_TAGS.has(tag)) return;
    if (excludeFormAndChrome && (tag === "FORM" || tag === "NAV" || tag === "HEADER" || tag === "FOOTER" || tag === "ASIDE" || tag === "DIALOG")) {
      return;
    }
    if (el.hasAttribute("hidden")) return;
    if ((el.getAttribute("aria-hidden") || "").trim().toLowerCase() === "true") return;
    for (const child of Array.from(el.childNodes)) {
      walk(child);
    }
  };
  walk(root);
  return normalizeVisibleText(parts.join(" "));
}

function countVisibleWords(text: string): number {
  if (!text) return 0;
  return text.split(/\s+/).filter(Boolean).length;
}

function resolveCanonicalHref(raw: unknown, pageUrl: string): string | null {
  if (typeof raw !== "string" || !raw.trim()) return null;
  try {
    const link = new URL(raw, pageUrl);
    link.hash = "";
    return link.href;
  } catch {
    return null;
  }
}

function matchesCanonicalUrl(raw: unknown, pageUrl: string): boolean {
  const resolved = resolveCanonicalHref(raw, pageUrl);
  if (!resolved) return false;
  if (resolved.replace(/\/$/, "") === pageUrl.replace(/\/$/, "")) return true;
  if (!publicArticleUrl(resolved)) return false;
  try {
    const resolvedPath = new URL(resolved).pathname;
    const pagePath = new URL(pageUrl).pathname;
    if (!hasSameArticlePathContinuity(resolvedPath, pagePath)) return false;
  } catch {
    return false;
  }
  const canonHost = publisherHost(resolved);
  const pageHost = publisherHost(pageUrl);
  if (!canonHost || !pageHost) return false;
  if (canonHost === pageHost) return true;
  if (firstPartyArticle(resolved, pageHost) || firstPartyArticle(pageUrl, canonHost)) return true;
  if (canonHost.endsWith(`.${pageHost}`)) return !isSharedHostingApexHost(pageHost);
  if (pageHost.endsWith(`.${canonHost}`)) return !isSharedHostingApexHost(canonHost);
  return false;
}

function hasBlockingPasswordForm(doc: Document): boolean {
  const inputs = Array.from(doc.querySelectorAll('form input[type="password"]'));
  if (inputs.length === 0) return false;
  const visibleInputs = inputs.filter(
    (el) => !el.closest('script, style, noscript, template, [hidden], [aria-hidden="true"]')
  );
  if (visibleInputs.length === 0) return false;
  if (visibleInputs.some((el) => Boolean(el.closest("article, main")))) return true;
  const proseRoot = doc.querySelector("article") ?? doc.querySelector("main") ?? doc.body;
  const proseWords = countVisibleWords(extractVisibleElementText(proseRoot, true));
  if (proseWords < 200) return true;
  // A bare top-level `<body> > <form>` with a password input (outside nav/header/footer/modal wrappers)
  // indicates an explicit login gate rather than site-wide navigation or modal chrome.
  return visibleInputs.some((el) => {
    const form = el.closest("form");
    return Boolean(form && form.parentElement === doc.body);
  });
}

// A nearby video, paywall widget or unrelated article in a JSON-LD graph cannot
// authorize publishing a rendered result. Check the requested article itself.
export function recoveryAccess(rawHtml: string, url: string) {
  const { document: doc } = parseHTML(rawHtml);
  const matchesExact = (raw: unknown, expected: string) => {
    const resolved = resolveCanonicalHref(raw, url);
    return resolved !== null && resolved.replace(/\/$/, "") === expected.replace(/\/$/, "");
  };
  const canonical = doc.querySelector('link[rel="canonical"]')?.getAttribute("href") ||
    getMetaContent(doc, ["og:url", "twitter:url"]);
  const canonicalOk = !canonical || matchesCanonicalUrl(canonical, url);
  const resolvedCanonical = canonical && canonicalOk ? resolveCanonicalHref(canonical, url) : null;
  const matchesNodeLink = (raw: unknown) =>
    matchesExact(raw, url) || (resolvedCanonical !== null && matchesExact(raw, resolvedCanonical));
  const visible = extractVisibleElementText(doc.body);
  const login = /^(?:sign in|log in|login|subscribe)(?:\s|$)/i;
  if (!canonicalOk || isBotChallengeShell(rawHtml, visible) ||
      login.test(doc.title?.trim() || "") || login.test(doc.querySelector("h1")?.textContent?.trim() || "") ||
      hasBlockingPasswordForm(doc) ||
      /(?:sign in|log in|register) to (?:continue|keep|finish|read)/i.test(visible)) {
    return { state: "blocked", expectedWords: 0 } as const;
  }

  let free = false;
  let marked = false;
  let expectedWords = 0;
  let articleCount = 0;
  let unbound = false;
  extractJsonLdMetadata(doc, url, node => {
    const types = Array.isArray(node["@type"]) ? node["@type"] : [node["@type"]];
    const isStrictArticle = types.some(
      t => typeof t === "string" && /^(?:https?:\/\/schema\.org\/)?(?:[a-z]*Article|BlogPosting)$/i.test(t.trim())
    );
    const isPrimaryPage = types.some(
      t => typeof t === "string" && /^(?:https?:\/\/schema\.org\/)?(?:WebPage|CreativeWork)$/i.test(t.trim())
    );
    if (!isStrictArticle && !isPrimaryPage) return;
    if (isStrictArticle) articleCount++;
    const page = node.mainEntityOfPage;
    const pageId = page && typeof page === "object" ? (page as Record<string, unknown>)["@id"] : page;
    const links = [node.url, pageId, node["@id"]].filter(v => v != null);
    if (!links.every(matchesNodeLink)) return;
    if (isStrictArticle && !links.length) unbound = true;
    const words = typeof node.wordCount === "string" ? Number(node.wordCount.replace(/,/g, "")) : node.wordCount;
    if (typeof words === "number" && Number.isSafeInteger(words) && words > 0) expectedWords = Math.max(expectedWords, words);
    const flag = node.isAccessibleForFree;
    if (typeof flag !== "boolean" && typeof flag !== "string") return;
    const label = String(flag).trim().toLowerCase();
    if (label === "false") marked = true;
    if (label === "true") free = true;
  });
  const access = getMetaContent(doc, ["article.access", "article:access"]);
  const template = getMetaContent(doc, ["article.template", "article:template"]);
  const subscription = /(?:^|[^a-z])(?:premium|subscribers?|metered|paid)(?:$|[^a-z])/i;
  if (subscription.test(access || "") || subscription.test(template || "")) marked = true;
  if ((expectedWords > 0 && expectedWords < 200) || (unbound && articleCount > 1)) {
    return { state: "blocked", expectedWords } as const;
  }
  if (marked) return { state: "marked", expectedWords } as const;
  if (free) return { state: "free", expectedWords } as const;
  return { state: "unknown", expectedWords } as const;
}

/** A verified free article with substantial prose but a declared length shortfall. */
export class PublicArticleShortfall extends Error {
  readonly expectedWords: number;
  constructor(expectedWords: number) {
    super("incomplete_article");
    this.expectedWords = expectedWords;
  }
}

interface ExtractedDomPassResult {
  articleHtml: string;
  prewalkedBlocks: RawBlock[] | null;
  title: string | null;
  byline: string | null;
  excerpt: string | null;
}

function extractDefuddleHtmlPass(
  reusableOrigDoc: Document | null,
  rawHtml: string,
  effectiveUrl: string,
  origFigureCaptions: Map<string, FigureCaptionEntry>,
  isWeChat: boolean
): ExtractedDomPassResult | null {
  const defuddleDoc = reusableOrigDoc ?? parseHTML(rawHtml).document;
  normalizeLazyImagesAndStripNoise(defuddleDoc, effectiveUrl);
  try {
    const defParsed = new Defuddle(defuddleDoc, {
      url: effectiveUrl,
      useAsync: false,
    }).parse();
    if (!defParsed?.content) return null;
    const { document: defContentDoc } = parseHTML(
      `<!doctype html><html><body>${defParsed.content}</body></html>`
    );
    normalizeLazyImagesAndStripNoise(defContentDoc, effectiveUrl);
    const defHtml = defContentDoc.body ? defContentDoc.body.innerHTML : defParsed.content;
    const defBlocks = convertArticleHtmlToFilteredBlocks(
      defHtml,
      effectiveUrl,
      origFigureCaptions,
      isWeChat
    );
    if (!hasSufficientExtractedProse(defBlocks)) return null;
    return {
      articleHtml: defHtml,
      prewalkedBlocks: defBlocks,
      title: defParsed.title ? cleanTextWhitespace(defParsed.title) : null,
      byline: defParsed.author ? cleanTextWhitespace(defParsed.author) : null,
      excerpt: defParsed.description ? cleanTextWhitespace(defParsed.description) : null,
    };
  } catch {
    return null;
  }
}

function extractReadabilityHtmlPass(rawHtml: string, effectiveUrl: string): ExtractedDomPassResult | null {
  const { document: readDoc } = parseHTML(rawHtml);
  normalizeLazyImagesAndStripNoise(readDoc, effectiveUrl);
  try {
    const reader = new Readability(readDoc, {
      charThreshold: 120,
      keepClasses: false,
    });
    const parsed = reader.parse();
    if (!parsed?.content) return null;
    const { document: contentDoc } = parseHTML(`<!doctype html><html><body>${parsed.content}</body></html>`);
    normalizeLazyImagesAndStripNoise(contentDoc, effectiveUrl);
    return {
      articleHtml: contentDoc.body ? contentDoc.body.innerHTML : parsed.content,
      prewalkedBlocks: null,
      title: parsed.title ? cleanTextWhitespace(parsed.title) : null,
      byline: parsed.byline ? cleanTextWhitespace(parsed.byline) : null,
      excerpt: parsed.excerpt ? cleanTextWhitespace(parsed.excerpt) : null,
    };
  } catch {
    return null;
  }
}

function extractSemanticFallbackHtmlPass(rawHtml: string, effectiveUrl: string): string {
  const { document: fallbackDoc } = parseHTML(rawHtml);
  normalizeLazyImagesAndStripNoise(fallbackDoc, effectiveUrl);
  const fallbackRoot =
    fallbackDoc.querySelector("article") ||
    fallbackDoc.querySelector("main") ||
    fallbackDoc.querySelector('[role="main"]') ||
    fallbackDoc.body;
  return fallbackRoot ? fallbackRoot.innerHTML : "";
}

export async function extractArticleFromHtml(
  rawHtml: string,
  effectiveUrl: string,
  publicOnly = false,
  isAuthorizedPrivate = false
): Promise<WebExtractResponse> {
  const parsedUrl = new URL(effectiveUrl);
  const cleanHost = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");
  const isWeChat = cleanHost.includes("weixin.qq.com");

  // Never feed tagless raw plaintext into linkedom/Readability or label it a rich HTML parse.
  if (!/<[a-z!/][^>]*>/i.test(rawHtml || "")) {
    const fallbackTitle = cleanFallbackTitle(effectiveUrl);
    return {
      title: fallbackTitle,
      authors: cleanHost ? [cleanHost] : [],
      site_name: null,
      theme_color: null,
      author_avatar_url: null,
      author_profile_url: null,
      summary: fallbackTitle,
      hero_image_url: null,
      published_at: null,
      estimated_reading_minutes: 0,
      blocks: [],
      quality_signals: computeQualitySignals(0, [], null),
      canonical_url: effectiveUrl,
      extractor_provider: "dom_readability",
      access_state: "fetch_failed",
      fallback_reason: "raw_plaintext_not_html",
    };
  }

  let origDoc: Document | null = parseHTML(rawHtml).document;
  const canonicalUrl = canonicalDocumentUrl(origDoc, effectiveUrl);

  // 1. Metadata & untouched-DOM media extraction (pre-Defuddle)
  const jsonLd = extractJsonLdMetadata(origDoc, effectiveUrl);
  const wechatMeta = isWeChat
    ? extractWeChatMetadata(rawHtml, origDoc, effectiveUrl)
    : { nickname: null, author: null, avatarUrl: null, publishedAt: null, title: null };
  const origFigureCaptions = extractFigureCaptionsFromDom(origDoc, effectiveUrl);

  const ogTitle = getMetaContent(origDoc, ["og:title", "twitter:title"]);
  const docTitle = origDoc.title ? cleanTextWhitespace(origDoc.title) : null;
  const h1RawText = origDoc.querySelector("h1")?.textContent;
  const h1Title = h1RawText ? cleanTextWhitespace(h1RawText) : null;

  const metaDescription = getMetaContent(origDoc, ["og:description", "description", "twitter:description"]);
  const rawHero = getMetaContent(origDoc, ["og:image", "og:image:secure_url", "twitter:image"]);
  const heroImageUrl = resolveHttpUrl(rawHero, effectiveUrl);
  const rawImgCount = countRawEditorialImages(origDoc, effectiveUrl);

  // Pre-read lightweight untouched-DOM metadata so Tier-1 Defuddle can reuse `origDoc`
  // without a redundant full `parseHTML(rawHtml)` whenever post-Defuddle author DOM scans are unnecessary.
  const rawMetaAuthor = getMetaContent(origDoc, ["author", "article:author", "parsely-author", "dc.creator"]);
  const siteName = getMetaContent(origDoc, ["og:site_name", "application-name"]);
  const resolvedSiteName = siteName || jsonLd.publisherName || null;
  const resolvedThemeColor = extractChromaticThemeColor(origDoc);
  const articleAccessMeta =
    getMetaContent(origDoc, ["article.access", "article:access", "lp.article:access"])?.toLowerCase() ?? null;
  const articleContentTierMeta =
    getMetaContent(origDoc, ["article:content_tier", "article.content_tier"])?.toLowerCase() ?? null;
  const articleTemplateMeta = getMetaContent(origDoc, ["article.template", "article:template"])?.toLowerCase() ?? null;
  const visibleOrigBodyText = extractVisibleElementText(origDoc.body);
  const hasPaywallDomBanner = Array.from(origDoc.querySelectorAll(PUBLIC_PAYWALL_BANNER_SELECTOR)).some(
    (el) => !el.closest('script, style, noscript, template, [hidden], [aria-hidden="true"]')
  );
  const hasMicrodataPaid = Array.from(origDoc.querySelectorAll("[itemprop][content]")).some(
    (el) =>
      (el.getAttribute("itemprop") || "").trim().toLowerCase() === "isaccessibleforfree" &&
      (el.getAttribute("content") || "").trim().toLowerCase() === "false" &&
      !el.closest('script, style, noscript, template, [itemprop="hasPart" i], .emailwall')
  );
  const effectiveIsAccessibleForFree = hasMicrodataPaid ? false : jsonLd.isAccessibleForFree;
  const hasPaidContentTierMeta = Boolean(
    articleContentTierMeta &&
      /(?:^|[^a-z])(?:locked|paid|subscriber|subscribers|premium|metered)(?:$|[^a-z])/i.test(articleContentTierMeta)
  );
  const publicOnlyDomPaywallSignal = publicOnly
    ? Boolean(hasPaywallDomBanner || PUBLIC_PAYWALL_PHRASE_RE.test(visibleOrigBodyText))
    : false;
  const authorContext: PublicationAuthorContext = {
    siteName: siteName || null,
    publisherName: jsonLd.publisherName || null,
  };
  const preDefuddleMetaAuthors =
    rawMetaAuthor &&
    !rawMetaAuthor.toLowerCase().startsWith("http://") &&
    !rawMetaAuthor.toLowerCase().startsWith("https://")
      ? rawMetaAuthor
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter((s) => Boolean(s) && !/^https?:\/\//i.test(s))
      : [];
  const preDefuddleAuthors = jsonLd.authorNames.length > 0 ? jsonLd.authorNames : preDefuddleMetaAuthors;
  const needsUntouchedOrigDocForAuthors =
    preDefuddleAuthors.length === 0 ||
    (!isWeChat && areAllPublicationBoilerplateAuthors(preDefuddleAuthors, effectiveUrl, authorContext));

  // Check structural editorial hero image & primary hero video BEFORE Defuddle/Readability strips lead slots/<iframe>
  const domHero = heroImageUrl ? findEditorialHeroInDom(origDoc, heroImageUrl, effectiveUrl) : null;
  const effectiveHeroImageUrl =
    domHero && heroImageUrl && hasSocialOverlayWatermark(heroImageUrl)
      ? domHero.mediaUrl
      : heroImageUrl;
  const heroVideo = extractPrimaryHeroVideo(origDoc, effectiveUrl, jsonLd.videoObject, effectiveHeroImageUrl);

  // Published date
  const publishedAt =
    wechatMeta.publishedAt ||
    jsonLd.publishedAt ||
    parseIsoDate(
      getMetaContent(origDoc, [
        "article:published_time",
        "og:article:published_time",
        "pubdate",
        "publishdate",
        "dc.date.issued",
        "date",
      ])
    ) ||
    parseIsoDate(origDoc.querySelector("time[datetime]")?.getAttribute("datetime"));

  // 2. Isolate primary article HTML and convert via Defuddle official Markdown + markdown-it
  let articleHtml: string | null = null;
  let prewalkedBlocks: RawBlock[] | null = null;
  let usedProvider: ExtractorProvider = "dom_readability";
  let readabilityTitle: string | null = null;
  let readabilityByline: string | null = null;
  let readabilityExcerpt: string | null = null;

  if (isWeChat && origDoc) {
    const wechatContent = origDoc.querySelector("#js_content");
    if (wechatContent) {
      normalizeLazyImagesAndStripNoise(wechatContent, effectiveUrl);
      articleHtml = wechatContent.innerHTML;
      prewalkedBlocks = convertArticleHtmlToFilteredBlocks(
        articleHtml,
        effectiveUrl,
        origFigureCaptions,
        true
      );
      usedProvider = "dom_readability";
    }
    origDoc = null;
  }

  if (!articleHtml) {
    // Tier 1: Defuddle (`defuddle/full`, `useAsync: false`) on a pre-normalized DOM.
    // Reuse `origDoc` directly whenever post-Defuddle author DOM queries will not inspect `origDoc`.
    const defResult = extractDefuddleHtmlPass(
      needsUntouchedOrigDocForAuthors ? null : origDoc,
      rawHtml,
      effectiveUrl,
      origFigureCaptions,
      isWeChat
    );
    if (defResult) {
      articleHtml = defResult.articleHtml;
      prewalkedBlocks = defResult.prewalkedBlocks;
      usedProvider = "dom_defuddle";
      readabilityTitle = defResult.title;
      readabilityByline = defResult.byline;
      readabilityExcerpt = defResult.excerpt;
    }
    if (!needsUntouchedOrigDocForAuthors) {
      origDoc = null;
    }
  }

  if (!articleHtml) {
    // Tier 2: @mozilla/readability safety fallback -> Defuddle createMarkdownContent
    const readResult = extractReadabilityHtmlPass(rawHtml, effectiveUrl);
    if (readResult) {
      readabilityTitle = readResult.title;
      readabilityByline = readResult.byline;
      readabilityExcerpt = readResult.excerpt;
      articleHtml = readResult.articleHtml;
      usedProvider = "dom_readability";
    } else {
      articleHtml = extractSemanticFallbackHtmlPass(rawHtml, effectiveUrl);
      usedProvider = "dom_readability";
    }
  }

  // 3. Resolve Title
  const resolvedTitle =
    wechatMeta.title ||
    ogTitle ||
    readabilityTitle ||
    h1Title ||
    docTitle ||
    cleanFallbackTitle(effectiveUrl);

  // 4. Resolve Authors, Publication Name, First-Party Brand Theme Color & Avatar
  let authors: string[] = [];
  let authorProfileUrl: string | null = jsonLd.authorProfileUrl;

  if (jsonLd.authorNames.length > 0) {
    authors = jsonLd.authorNames;
  } else if (preDefuddleMetaAuthors.length > 0) {
    authors = preDefuddleMetaAuthors;
  } else if (readabilityByline && origDoc) {
    const parsedByline = splitOriginAuthors(readabilityByline).filter(
      (name) => !isDefuddleBylineBackedOnlyByExcludedOrProseLink(name, origDoc!, effectiveUrl)
    );
    authors = deprioritizePublicationDeskAuthors(parsedByline, effectiveUrl, authorContext);
  }

  if (
    origDoc &&
    !isWeChat &&
    (authors.length === 0 || areAllPublicationBoilerplateAuthors(authors, effectiveUrl, authorContext))
  ) {
    const nearH1Candidates = extractNearH1AuthorLinks(origDoc, effectiveUrl, authorContext);
    if (
      nearH1Candidates.length > 0 &&
      (authors.length === 0 ||
        nearH1Candidates.some(
          (candidate) => !isPublicationDeskOrBoilerplateAuthor(candidate.name, effectiveUrl, authorContext)
        ))
    ) {
      authors = nearH1Candidates.map((candidate) => candidate.name);
      if (!authorProfileUrl) {
        authorProfileUrl = nearH1Candidates[0].profileUrl;
      }
    }
  }
  origDoc = null;

  if (authors.length === 0) {
    if (siteName) {
      authors = [siteName];
    } else if (jsonLd.publisherName) {
      authors = [jsonLd.publisherName];
    } else if (cleanHost) {
      authors = [cleanHost];
    }
  }

  if (isWeChat && wechatMeta.nickname) {
    const existingAuthor = wechatMeta.author || authors[0] || "";
    if (
      existingAuthor &&
      existingAuthor.toLowerCase() !== wechatMeta.nickname.toLowerCase() &&
      !existingAuthor.toLowerCase().includes("weixin.qq.com")
    ) {
      authors = [`${wechatMeta.nickname} · ${existingAuthor}`];
    } else {
      authors = [wechatMeta.nickname];
    }
  }

  const authorAvatarUrl = wechatMeta.avatarUrl || jsonLd.authorAvatarUrl || null;

  // 5. Convert cleaned HTML to canonical Markdown blocks if not already pre-converted in Tier-1
  let parsedBlocks: RawBlock[] =
    prewalkedBlocks !== null
      ? [...prewalkedBlocks]
      : articleHtml
        ? convertArticleHtmlToFilteredBlocks(articleHtml, effectiveUrl, origFigureCaptions, isWeChat)
        : [];

  // Drop duplicate leading heading matching the article title
  if (
    parsedBlocks.length > 0 &&
    parsedBlocks[0].block_type === "heading" &&
    parsedBlocks[0].plain_text.toLowerCase() === resolvedTitle.toLowerCase()
  ) {
    parsedBlocks.shift();
  }

  // 6. Universal hero promotion: playable `video` hero takes precedence over static `cover` photo
  const finalRawBlocks: RawBlock[] = [];
  let promotedLeadCoverUrl: string | null = null;
  if (heroVideo) {
    finalRawBlocks.push({
      block_type: "video",
      level: null,
      plain_text: heroVideo.caption || resolvedTitle,
      media_ref: heroVideo.posterUrl,
      video_url: heroVideo.videoUrl,
      embed_url: heroVideo.embedUrl,
      duration_seconds: heroVideo.durationSeconds,
      provider: heroVideo.provider,
    });
    parsedBlocks = parsedBlocks.filter((b) => {
      if (b.block_type !== "image" || !b.media_ref) return true;
      if (heroVideo.posterUrl && imagesMatchEditorialAsset(b.media_ref, heroVideo.posterUrl)) return false;
      if (heroImageUrl && imagesMatchEditorialAsset(b.media_ref, heroImageUrl)) return false;
      return true;
    });
  } else if (effectiveHeroImageUrl) {
    const firstIsMatchingHero =
      parsedBlocks.length > 0 &&
      parsedBlocks[0].block_type === "image" &&
      parsedBlocks[0].media_ref !== null &&
      imagesMatchEditorialAsset(parsedBlocks[0].media_ref, effectiveHeroImageUrl);

    if (firstIsMatchingHero) {
      const lead = parsedBlocks.shift()!;
      const coverMediaRef = domHero?.mediaUrl || lead.media_ref;
      promotedLeadCoverUrl = coverMediaRef;
      // Prefer real <figcaption> from the untouched DOM over screen-reader <img alt> prose
      const coverCaption = domHero?.caption || lead.plain_text || "";
      finalRawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: coverCaption,
        media_ref: coverMediaRef,
        alt: lead.alt ?? null,
      });
      if (
        domHero?.caption &&
        parsedBlocks.length > 0 &&
        parsedBlocks[0].block_type === "paragraph" &&
        cleanTextWhitespace(parsedBlocks[0].plain_text).toLowerCase() ===
          cleanTextWhitespace(domHero.caption).toLowerCase()
      ) {
        parsedBlocks.shift();
      }
    } else if (domHero) {
      promotedLeadCoverUrl = domHero.mediaUrl;
      finalRawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: domHero.caption,
        media_ref: domHero.mediaUrl,
      });
      parsedBlocks = parsedBlocks.filter(
        (b) =>
          !(
            b.block_type === "image" &&
            b.media_ref &&
            (imagesMatchEditorialAsset(b.media_ref, domHero.mediaUrl) ||
              imagesMatchEditorialAsset(b.media_ref, effectiveHeroImageUrl))
          )
      );
      if (
        domHero.caption &&
        parsedBlocks.length > 0 &&
        parsedBlocks[0].block_type === "paragraph" &&
        cleanTextWhitespace(parsedBlocks[0].plain_text).toLowerCase() ===
          cleanTextWhitespace(domHero.caption).toLowerCase()
      ) {
        parsedBlocks.shift();
      }
    } else if (
      parsedBlocks.length > 0 &&
      parsedBlocks[0].block_type === "image" &&
      parsedBlocks[0].media_ref !== null &&
      !NOISE_IMAGE_URL_RE.test(parsedBlocks[0].media_ref)
    ) {
      // Universal lead image promotion: when the first extracted block before prose is a real
      // editorial photograph (e.g. cross-CDN lede photo where og:image lives on a social CDN),
      // promote it directly to `cover` without site-specific domain whitelists.
      const lead = parsedBlocks.shift()!;
      promotedLeadCoverUrl = lead.media_ref;
      finalRawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: lead.plain_text || "",
        media_ref: lead.media_ref,
        alt: lead.alt ?? null,
      });
    }
  } else if (
    parsedBlocks.length > 0 &&
    parsedBlocks[0].block_type === "image" &&
    parsedBlocks[0].media_ref !== null &&
    !NOISE_IMAGE_URL_RE.test(parsedBlocks[0].media_ref)
  ) {
    const lead = parsedBlocks.shift()!;
    promotedLeadCoverUrl = lead.media_ref;
    finalRawBlocks.push({
      block_type: "cover",
      level: null,
      plain_text: lead.plain_text || "",
      media_ref: lead.media_ref,
      alt: lead.alt ?? null,
    });
  }

  for (const b of parsedBlocks) {
    finalRawBlocks.push(b);
  }

  // Ensure non-empty blocks if metaDescription exists
  const hasProse = finalRawBlocks.some(
    (b) =>
      b.block_type !== "image" &&
      b.block_type !== "cover" &&
      b.block_type !== "video" &&
      b.block_type !== "divider"
  );
  if (!hasProse && metaDescription) {
    finalRawBlocks.push({
      block_type: "paragraph",
      level: null,
      plain_text: metaDescription,
      media_ref: null,
    });
  }

  // Trim leading/trailing dividers
  while (finalRawBlocks.length > 0 && finalRawBlocks[0].block_type === "divider") {
    finalRawBlocks.shift();
  }
  while (finalRawBlocks.length > 0 && finalRawBlocks[finalRawBlocks.length - 1].block_type === "divider") {
    finalRawBlocks.pop();
  }

  // 7. Build canonical markdown_v1 envelope (markdown_body + minimal sidecar + deterministic blocks[])
  const { markdownBody, contentSha256, sidecar, blocks } = finalizeCanonicalMarkdownBlocks(
    finalRawBlocks,
    effectiveUrl
  );

  const firstPara = blocks.find((b) => b.block_type === "paragraph" && b.plain_text.length > 0)?.plain_text;
  const rawSummary = firstPara || readabilityExcerpt || metaDescription || resolvedTitle;
  const summary = rawSummary.length > 280 ? `${rawSummary.slice(0, 277).trimEnd()}...` : rawSummary;

  const effectiveHeroImage = effectiveHeroImageUrl || promotedLeadCoverUrl || heroVideo?.posterUrl || null;
  if (publicOnly && (
    effectiveIsAccessibleForFree === false ||
    (articleAccessMeta && !["free", "public", "open"].includes(articleAccessMeta)) ||
    hasPaidContentTierMeta ||
    /preview|premium|subscriber|metered|paid/.test(articleTemplateMeta || "") ||
    publicOnlyDomPaywallSignal
  )) throw new Error("restricted_article");
  const initialQualitySignals = computeQualitySignals(rawImgCount, blocks, effectiveHeroImage);
  const accessAssessment = classifyExtractedAccessState({
    blocks,
    rawHtml,
    effectiveUrl,
    qualitySignals: initialQualitySignals,
    declaredWordCount: jsonLd.declaredWordCount,
    isAccessibleForFree: effectiveIsAccessibleForFree,
    articleAccess: articleAccessMeta,
    articleContentTier: articleContentTierMeta,
    articleTemplate: articleTemplateMeta,
    isAuthorizedPrivate,
    hasPaywallDomBanner,
    visibleBodyText: visibleOrigBodyText,
  });

  if (publicOnly && jsonLd.declaredWordCount) {
    const words = initialQualitySignals.word_count;
    const ratio = words >= 500 ? 0.75 : 0.85;
    const minimum = jsonLd.declaredWordCount * ratio;
    if (words < minimum && words + retainedCaptionWords(blocks, origFigureCaptions) < minimum) {
      if (effectiveIsAccessibleForFree !== false && accessAssessment.accessState === "public_full" &&
          words >= 200 && matchesCanonicalUrl(canonicalUrl, effectiveUrl)) {
        throw new PublicArticleShortfall(jsonLd.declaredWordCount);
      }
      throw new Error("incomplete_article");
    }
  }

  const finalBlocks = accessAssessment.accessState === "fetch_failed" ? [] : blocks;
  const sanitizedHeroImage =
    effectiveHeroImage && /apple\.news\/images\/|appicon_v\d+/i.test(effectiveHeroImage)
      ? null
      : effectiveHeroImage;
  const qualitySignals =
    finalBlocks === blocks
      ? initialQualitySignals
      : computeQualitySignals(rawImgCount, finalBlocks, sanitizedHeroImage);

  return {
    title: resolvedTitle,
    authors,
    site_name: resolvedSiteName,
    theme_color: resolvedThemeColor,
    author_avatar_url: authorAvatarUrl,
    author_profile_url: authorProfileUrl,
    summary:
      accessAssessment.accessState === "fetch_failed"
        ? metaDescription || resolvedTitle
        : summary,
    hero_image_url: sanitizedHeroImage,
    ...(heroVideo && accessAssessment.accessState !== "fetch_failed"
      ? {
          hero_video_url: heroVideo.videoUrl,
          hero_video_embed_url: heroVideo.embedUrl,
          hero_video_poster_url: heroVideo.posterUrl,
          hero_video_duration_seconds: heroVideo.durationSeconds,
          hero_video_provider: heroVideo.provider,
          content_type: "video" as const,
        }
      : {}),
    published_at: publishedAt,
    estimated_reading_minutes:
      accessAssessment.accessState === "fetch_failed" ? 0 : estimateReadingMinutes(finalRawBlocks),
    ...(accessAssessment.accessState !== "fetch_failed"
      ? {
          content_format: MARKDOWN_V1_CONTENT_FORMAT,
          markdown_body: markdownBody,
          content_sha256: contentSha256,
          sidecar,
        }
      : {}),
    blocks: finalBlocks,
    quality_signals: qualitySignals,
    canonical_url: canonicalUrl,
    extractor_provider: usedProvider,
    access_state: accessAssessment.accessState,
    ...(accessAssessment.fallbackReason ? { fallback_reason: accessAssessment.fallbackReason } : {}),
  };
}

const INTERSTITIAL_SHELL_PHRASES = [
  "opening story",
  "if the story doesn't open",
  "if the story doesn’t open",
  "learn more about apple news",
  "click here tap here",
  "you are being redirected",
  "please wait while we redirect",
  "enable javascript and cookies to continue",
  "checking your browser before accessing",
];

const BOT_CHALLENGE_TITLE_RE =
  /(access\s+(to\s+this\s+page\s+has\s+been\s+)?denied|just\s+a\s+moment|attention\s+required|are\s+you\s+a\s+robot|robot\s+or\s+human|please\s+enable\s+js|verify\s+you\s+are\s+human|403\s+forbidden|401\s+unauthorized)/i;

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

function normalizeVisibleText(text: string): string {
  return text.toLowerCase().replace(/\s+/g, " ").trim();
}

function isBotChallengeShell(rawHtml: string | undefined, visibleText: string): boolean {
  const titleMatch = rawHtml ? /<title[^>]*>([\s\S]*?)<\/title>/i.exec(rawHtml) : null;
  const title = normalizeVisibleText(titleMatch?.[1] || "");
  if (title && BOT_CHALLENGE_TITLE_RE.test(title)) return true;
  const normalized = normalizeVisibleText(visibleText);
  if (!normalized) return false;
  let hits = 0;
  for (const phrase of BOT_CHALLENGE_PHRASES) {
    if (normalized.includes(phrase)) hits += 1;
  }
  return hits >= 2;
}

const PAYWALL_TEASER_MARKERS = [
  "subscribe to continue reading",
  "subscribe to read the full",
  "already a subscriber",
  "sign in to read",
  "create a free account to continue",
  "become a member to read",
  "this article is for subscribers only",
  "continue reading your article with a wsj",
  "continue reading with a",
];

const COOKIE_OR_JS_WALL_MARKERS = [
  "please enable javascript",
  "enable javascript and cookies",
  "javascript is required",
  "checking your browser before accessing",
  "just a moment...",
  "verify you are human",
  "accept all cookies to continue",
  "we value your privacy",
  "please turn javascript on",
  "browser does not support javascript",
];

export function detectInterstitialOrRedirectShell(
  blocks: ExtractedBlock[],
  rawHtml?: string,
  effectiveUrl?: string
): { isInterstitial: boolean; reason: string | null } {
  const proseText = blocks
    .filter((b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "video" && b.block_type !== "divider")
    .map((b) => b.plain_text)
    .join(" ")
    .toLowerCase()
    .replace(/\s+/g, " ")
    .trim();

  const words = proseText ? proseText.split(" ").filter(Boolean).length : 0;

  if (isBotChallengeShell(rawHtml, proseText)) {
    return { isInterstitial: true, reason: "bot_challenge_shell" };
  }

  // Apple News interstitial shell signature (structural match, never mis-ingested as article prose)
  const hasOpeningStory = proseText.includes("opening story");
  const hasAppleNewsLinkText =
    proseText.includes("learn more about apple news") ||
    proseText.includes("if the story doesn't open") ||
    proseText.includes("if the story doesn’t open") ||
    proseText.includes("click here tap here");
  if ((hasOpeningStory && hasAppleNewsLinkText) || (hasOpeningStory && words < 80)) {
    return { isInterstitial: true, reason: "apple_news_interstitial" };
  }

  // Hostname is still apple.news with low-word-count shell or applenewss:// scheme
  if (effectiveUrl) {
    try {
      const host = new URL(effectiveUrl).hostname.toLowerCase();
      if (
        (host === "apple.news" || host.endsWith(".apple.news")) &&
        (words < 120 || (rawHtml && /applenewss:\/\/|appicon_v\d+\.png/i.test(rawHtml)))
      ) {
        return { isInterstitial: true, reason: "apple_news_interstitial" };
      }
    } catch {
      // Ignore invalid URL
    }
  }

  // Generic redirect / JS-required / bot-challenge shell with minimal prose
  if (words < 80) {
    let phraseHits = 0;
    for (const phrase of INTERSTITIAL_SHELL_PHRASES) {
      if (proseText.includes(phrase)) {
        phraseHits += 1;
      }
    }
    if (phraseHits >= 2 || (phraseHits >= 1 && words < 40)) {
      return { isInterstitial: true, reason: "redirect_or_interstitial_shell" };
    }
  }

  return { isInterstitial: false, reason: null };
}

export const PUBLIC_PAYWALL_BANNER_SELECTOR = '.paywall, .paywall-banner, [data-paywall="true"]';

export const PUBLIC_PAYWALL_PHRASE_RE =
  /\b(?:subscribe|sign in|register|log in)(?:\s+[^\s.,;!?]+){0,7}\s+to\s+(?:(?:continue|keep|finish)\s+(?:reading|read)|read\s+(?:the\s+)?(?:full|rest|entire)\b)|\bsubscribers?\s+only\b|\bunlock\s+(?:the|this)\s+(?:full\s+)?article\b|\b(?:sign in|log in|register)(?:\s+[^\s.,;!?]+){0,7}\s+to\s+(?:continue|keep|finish|read)\b/i;

const PAID_ACCESS_META_VALUE_RE =
  /(?:^|[^a-z])(?:paid|subscriber|subscribers|premium|metered|locked)(?:$|[^a-z])/i;

export function classifyExtractedAccessState(params: {
  blocks: ExtractedBlock[];
  rawHtml?: string;
  effectiveUrl: string;
  qualitySignals: ExtractionQualitySignals;
  declaredWordCount?: number | null;
  isAccessibleForFree?: boolean | null;
  articleAccess?: string | null;
  articleContentTier?: string | null;
  articleTemplate?: string | null;
  isAuthorizedPrivate?: boolean;
  hasPaywallDomBanner?: boolean;
  visibleBodyText?: string;
}): {
  accessState: "public_full" | "paywall_preview" | "partial_extraction" | "fetch_failed";
  fallbackReason: string | null;
} {
  const interstitial = detectInterstitialOrRedirectShell(
    params.blocks,
    params.rawHtml,
    params.effectiveUrl
  );
  if (interstitial.isInterstitial) {
    return {
      accessState: "fetch_failed",
      fallbackReason: interstitial.reason || "interstitial_rejected",
    };
  }

  const extractedWords = params.qualitySignals.word_count;
  const declaredWords = params.declaredWordCount ?? null;
  const hasExplicitPaidAccessMeta = Boolean(
    (params.articleAccess && PAID_ACCESS_META_VALUE_RE.test(params.articleAccess)) ||
      (params.articleContentTier && PAID_ACCESS_META_VALUE_RE.test(params.articleContentTier))
  );
  const isPaidMeta =
    params.isAccessibleForFree === false ||
    hasExplicitPaidAccessMeta ||
    params.articleTemplate === "preview";

  // Publisher metadata declares a full word count, is marked paid/preview, and extracted prose is severely truncated
  if (
    !params.isAuthorizedPrivate &&
    isPaidMeta &&
    declaredWords !== null &&
    declaredWords >= 300 &&
    extractedWords < Math.floor(declaredWords * 0.35)
  ) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "metadata_preview_truncated",
    };
  }

  // Publisher explicitly marks template=preview with short body
  if (!params.isAuthorizedPrivate && params.articleTemplate === "preview" && extractedWords < 250) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "publisher_preview_template",
    };
  }

  // Paywall teaser text combined with paid metadata or short truncated body
  const combinedProseLower = params.blocks
    .filter((b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "video")
    .map((b) => b.plain_text)
    .join(" ")
    .toLowerCase();
  const visibleTextLower = (params.visibleBodyText || "").toLowerCase();
  const hasVisiblePaywallTeaser =
    PAYWALL_TEASER_MARKERS.some((m) => visibleTextLower.includes(m)) ||
    PUBLIC_PAYWALL_PHRASE_RE.test(visibleTextLower);
  const hasExplicitActionGate =
    PUBLIC_PAYWALL_PHRASE_RE.test(visibleTextLower) ||
    PUBLIC_PAYWALL_PHRASE_RE.test(combinedProseLower);
  const hasExplicitPaywallWall = Boolean(params.hasPaywallDomBanner) || hasExplicitActionGate;
  const hasTeaserMarker =
    PAYWALL_TEASER_MARKERS.some((m) => combinedProseLower.includes(m)) ||
    (extractedWords < 220 && (Boolean(params.hasPaywallDomBanner) || hasVisiblePaywallTeaser));
  if (!params.isAuthorizedPrivate && hasTeaserMarker && (isPaidMeta || extractedWords < 220)) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "paywall_teaser_detected",
    };
  }

  // Constitution IV: primary-article JSON-LD or Microdata `isAccessibleForFree === false` MUST always fail closed
  // on unauthenticated captures even when declaredWordCount / teaser heuristics do not fire.
  if (params.isAccessibleForFree === false && !params.isAuthorizedPrivate) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "paywall_jsonld_declared",
    };
  }

  // Constitution IV: explicit non-free publisher access/tier meta tags fail closed on unauthenticated captures.
  if (hasExplicitPaidAccessMeta && !params.isAuthorizedPrivate) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "publisher_paid_metadata",
    };
  }

  // Constitution IV: explicit metered paywall walls (>220w previews with visible paywall CTA
  // or visible paywall banner) MUST fail closed even without JSON-LD `isAccessibleForFree === false`.
  if (hasExplicitPaywallWall && !params.isAuthorizedPrivate) {
    return {
      accessState: "paywall_preview",
      fallbackReason: "paywall_teaser_detected",
    };
  }

  // Match the Django extraction contract: an HTTP-200 JS/cookie wall or thin shell is
  // partial content, never a truthful `public_full` article.
  const hasCookieOrJsWall = COOKIE_OR_JS_WALL_MARKERS.some((marker) => combinedProseLower.includes(marker));
  if (hasCookieOrJsWall && extractedWords < 120) {
    return {
      accessState: "partial_extraction",
      fallbackReason: "http200_incomplete",
    };
  }

  const substantiveBlocks = params.blocks.filter(
    (b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "divider"
  );
  const isThin = params.qualitySignals.word_count < 40 || substantiveBlocks.length < 2;
  const rawHtml = params.rawHtml || "";
  const scriptTagCount = (rawHtml.match(/<script\b/gi) || []).length;
  const looksLikeDynamicShell = rawHtml.length > 20_000 && scriptTagCount >= 3;
  if (isThin && looksLikeDynamicShell) {
    return {
      accessState: "partial_extraction",
      fallbackReason: "http200_incomplete",
    };
  }

  return {
    accessState: "public_full",
    fallbackReason: null,
  };
}

async function fetchHtmlWithTimeout(
  targetUrl: string
): Promise<{ html: string; effectiveUrl: string; contentType: string }> {
  const parsed = new URL(targetUrl);
  const isWeChat = parsed.hostname.toLowerCase().includes("weixin.qq.com");
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);

  try {
    const resp = await fetch(targetUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": isWeChat ? MOBILE_USER_AGENT : DESKTOP_USER_AGENT,
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,text/markdown;q=0.8,*/*;q=0.7",
        "Accept-Language": isWeChat ? "zh-CN,zh;q=0.9,en;q=0.8" : "en-US,en;q=0.9,zh-CN;q=0.8",
        "Cache-Control": "no-cache",
      },
    });

    if (!resp.ok) {
      throw new HttpStatusError(resp.status);
    }

    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    if (
      contentType.includes("application/rss+xml") ||
      contentType.includes("application/atom+xml") ||
      contentType.startsWith("audio/") ||
      contentType.startsWith("video/") ||
      contentType.startsWith("image/") ||
      contentType.includes("application/pdf") ||
      /\btext\/plain\b/.test(contentType)
    ) {
      throw new UnsupportedContentTypeError(contentType);
    }

    const buffer = await resp.arrayBuffer();
    if (buffer.byteLength === 0) {
      throw new Error("Empty response body");
    }
    if (buffer.byteLength > MAX_HTML_BYTES) {
      throw new Error("Response exceeds maximum allowed HTML size");
    }

    let html = new TextDecoder("utf-8", { fatal: false }).decode(buffer);
    // Re-decode GBK/GB18030 if explicitly declared
    const charsetMatch =
      contentType.match(/charset=([\w-]+)/i) ||
      html.slice(0, 2048).match(/<meta[^>]+charset=["']?([\w-]+)/i);
    const charset = charsetMatch?.[1]?.toLowerCase();
    if (charset && (charset === "gbk" || charset === "gb2312" || charset === "gb18030")) {
      try {
        html = new TextDecoder("gb18030", { fatal: false }).decode(buffer);
      } catch {
        // Keep UTF-8 fallback if gb18030 is unavailable
      }
    }

    return {
      html,
      effectiveUrl: resp.url || targetUrl,
      contentType,
    };
  } finally {
    clearTimeout(timer);
  }
}

class HttpStatusError extends Error {
  status: number;
  constructor(status: number) {
    super(`Upstream returned HTTP ${status}`);
    this.status = status;
  }
}

class UnsupportedContentTypeError extends Error {
  contentType: string;
  constructor(contentType: string) {
    super(`Unsupported content type: ${contentType}`);
    this.contentType = contentType;
  }
}

function buildUpstreamHttpErrorResponse(
  err: HttpStatusError,
  skippedProviders?: string[]
): Response {
  const status = err.status;
  const errorCategory =
    status === 401
      ? "http_401"
      : status === 402
        ? "http_402"
        : status === 403
          ? "http_403"
          : status === 404 || status === 410
            ? "http_404"
            : status === 429
              ? "http_429"
              : status >= 500 && status <= 599
                ? "http_5xx"
                : "http_other";
  const accessState =
    status === 401 || status === 402 || status === 403 ? "access_restricted" : "fetch_failed";
  return Response.json(
    {
      code: "UPSTREAM_HTTP_ERROR",
      status,
      upstream_status: status,
      error_category: errorCategory,
      access_state: accessState,
      fallback_reason: `http_${status}`,
      message: err.message,
      ...(skippedProviders ? { skipped_providers: skippedProviders } : {}),
    },
    { status: 502 }
  );
}

const EXA_CONTENTS_TIMEOUT_MS = 15_000;
const FIRECRAWL_SCRAPE_TIMEOUT_MS = 20_000;
const MIN_RICH_TEXT_BLOCKS = 3;
const MIN_RICH_TOTAL_CHARS = 300;

function measureExtractionRichness(result: WebExtractResponse | null): {
  textBlockCount: number;
  totalChars: number;
} {
  if (!result) return { textBlockCount: 0, totalChars: 0 };
  let textBlockCount = 0;
  let totalChars = 0;
  for (const b of result.blocks) {
    if (
      b.block_type === "image" ||
      b.block_type === "cover" ||
      b.block_type === "video" ||
      b.block_type === "divider"
    ) {
      continue;
    }
    const len = b.plain_text.trim().length;
    if (len > 0) {
      textBlockCount += 1;
      totalChars += len;
    }
  }
  return { textBlockCount, totalChars };
}

function isThinExtraction(result: WebExtractResponse | null): boolean {
  if (result?.content_type === "video" && result.blocks.some((b) => b.block_type === "video")) {
    return false;
  }
  const { textBlockCount, totalChars } = measureExtractionRichness(result);
  return textBlockCount < MIN_RICH_TEXT_BLOCKS || totalChars < MIN_RICH_TOTAL_CHARS;
}

function isFactualPaywallExtraction(result: WebExtractResponse | null): boolean {
  return result?.access_state === "paywall_preview" || result?.access_state === "paywall_direct";
}

function pickRicherExtraction(
  current: WebExtractResponse | null,
  candidate: WebExtractResponse | null
): WebExtractResponse | null {
  if (!candidate) return current;
  if (!current) return candidate;
  // Constitution IV: never overwrite a factual paywall classification with a non-paywall fallback.
  if (isFactualPaywallExtraction(current) && !isFactualPaywallExtraction(candidate)) {
    return current;
  }
  if (isFactualPaywallExtraction(candidate) && !isFactualPaywallExtraction(current)) {
    return candidate;
  }
  const curStats = measureExtractionRichness(current);
  const candStats = measureExtractionRichness(candidate);
  if (candStats.totalChars > curStats.totalChars) return candidate;
  if (candStats.totalChars === curStats.totalChars && candStats.textBlockCount > curStats.textBlockCount) {
    return candidate;
  }
  return current;
}

function extractMarkdownFrontmatter(rawMarkdown: string): {
  body: string;
  title?: string;
  authors?: string[];
  description?: string;
  publishedAt?: string;
} {
  const normalized = rawMarkdown.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
  const fmMatch = /^---\n([\s\S]*?)\n---\n?([\s\S]*)$/.exec(normalized);
  if (!fmMatch) {
    return { body: normalized };
  }
  const fmBlock = fmMatch[1];
  const body = fmMatch[2];
  let title: string | undefined;
  let authors: string[] | undefined;
  let description: string | undefined;
  let publishedAt: string | undefined;

  for (const line of fmBlock.split("\n")) {
    const kv = /^([a-zA-Z0-9_-]+)\s*:\s*(.+)$/.exec(line.trim());
    if (!kv) continue;
    const key = kv[1].toLowerCase();
    const val = kv[2].trim().replace(/^["']|["']$/g, "").trim();
    if (!val) continue;
    if (key === "title" && !title) title = val;
    else if ((key === "author" || key === "authors") && !authors) {
      authors = val
        .split(",")
        .map((a) => cleanTextWhitespace(a))
        .filter(Boolean);
    } else if ((key === "description" || key === "summary") && !description) {
      description = val;
    } else if ((key === "date" || key === "published" || key === "published_at") && !publishedAt) {
      publishedAt = val;
    }
  }

  return { body, title, authors, description, publishedAt };
}

async function buildExtractResponseFromMarkdown(params: {
  markdown: string;
  effectiveUrl: string;
  provider: ExtractorProvider;
  title?: string | null;
  authors?: string[];
  description?: string | null;
  heroImageUrl?: string | null;
  publishedAt?: string | null;
}): Promise<WebExtractResponse | null> {
  if (!params.markdown || !params.markdown.trim()) return null;

  const frontmatter = extractMarkdownFrontmatter(params.markdown);
  const cleanedSource = stripHtmlCommentsSafely(frontmatter.body).trim();
  if (!cleanedSource) return null;

  const parsedDoc = parseMarkdownToCanonicalDocument(cleanedSource, null, {
    baseUrl: params.effectiveUrl,
    splitInlineImages: true,
  });
  if (parsedDoc.blocks.length === 0) return null;

  // AST-based image count (replaces brittle regex image counter)
  const rawImgCount = parsedDoc.blocks.filter(
    (b) => b.block_type === "image" || b.block_type === "cover"
  ).length;

  const seenImages = new Set<string>();
  const rawBlocks: RawBlock[] = [];

  for (const b of parsedDoc.blocks) {
    if (b.block_type === "image" || b.block_type === "cover") {
      if (!b.media_ref || NOISE_IMAGE_URL_RE.test(b.media_ref)) continue;
      const key = figureRenditionKey(b.media_ref) ?? b.media_ref;
      if (seenImages.has(key)) continue;
      seenImages.add(key);

      const cleanedCaption = cleanTextWhitespace(b.plain_text || "");
      const safeCaption =
        cleanedCaption && !NOISE_IMAGE_ALT_RE.test(cleanedCaption) && cleanedCaption.length <= 240
          ? cleanedCaption
          : "";
      rawBlocks.push({
        block_type: b.block_type,
        level: null,
        plain_text: safeCaption,
        media_ref: b.media_ref,
        rich_spans: [],
        md_fragment: `![${escapeMarkdownImageAlt(safeCaption)}](${b.media_ref})`,
      });
      continue;
    }

    if (b.block_type === "divider") {
      if (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type !== "divider") {
        rawBlocks.push({
          block_type: "divider",
          level: null,
          plain_text: "",
          media_ref: null,
          rich_spans: [],
          md_fragment: "---",
        });
      }
      continue;
    }

    if (b.block_type === "code" || b.block_type === "formula" || b.block_type === "table") {
      if (!b.plain_text.trim()) continue;
      rawBlocks.push({
        block_type: b.block_type,
        level: b.level,
        plain_text: b.plain_text,
        media_ref: null,
        rich_spans: b.rich_spans,
        media_meta: b.media_meta ?? null,
        md_fragment: b.md_fragment,
      });
      continue;
    }

    const cleanedText = cleanTextWhitespace(b.plain_text);
    if (!cleanedText || isNoiseParagraph(cleanedText)) continue;
    rawBlocks.push({
      block_type: b.block_type,
      level: b.level,
      plain_text: b.plain_text.trim(),
      media_ref: b.media_ref,
      rich_spans: b.rich_spans,
      media_meta: b.media_meta ?? null,
      md_fragment: b.md_fragment,
    });
  }

  while (rawBlocks.length > 0 && rawBlocks[0].block_type === "divider") {
    rawBlocks.shift();
  }
  while (rawBlocks.length > 0 && rawBlocks[rawBlocks.length - 1].block_type === "divider") {
    rawBlocks.pop();
  }
  if (rawBlocks.length === 0) return null;

  const parsedUrl = new URL(params.effectiveUrl);
  const cleanHost = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");

  const firstHeading = rawBlocks.find((b) => b.block_type === "heading")?.plain_text || null;
  const resolvedTitle =
    (params.title ? cleanTextWhitespace(params.title) : null) ||
    (frontmatter.title ? cleanTextWhitespace(frontmatter.title) : null) ||
    firstHeading ||
    cleanFallbackTitle(params.effectiveUrl);

  // Drop duplicate leading heading matching the article title
  if (
    rawBlocks.length > 0 &&
    rawBlocks[0].block_type === "heading" &&
    rawBlocks[0].plain_text.toLowerCase() === resolvedTitle.toLowerCase()
  ) {
    rawBlocks.shift();
  }

  const resolvedHero = resolveHttpUrl(params.heroImageUrl, params.effectiveUrl);

  // Promote editorial hero image to a top `cover` block (signal-based social-card filter, zero domain list)
  if (resolvedHero && !isLikelySocialShareCardUrl(resolvedHero)) {
    const firstIsMatchingHero =
      rawBlocks.length > 0 &&
      rawBlocks[0].block_type === "image" &&
      rawBlocks[0].media_ref !== null &&
      imagesMatchEditorialAsset(rawBlocks[0].media_ref, resolvedHero);

    if (firstIsMatchingHero) {
      rawBlocks[0].block_type = "cover";
    } else if (!rawBlocks.some((b) => b.block_type === "cover")) {
      const filtered = rawBlocks.filter(
        (b) => !(b.block_type === "image" && b.media_ref && imagesMatchEditorialAsset(b.media_ref, resolvedHero))
      );
      rawBlocks.length = 0;
      rawBlocks.push({
        block_type: "cover",
        level: null,
        plain_text: "",
        media_ref: resolvedHero,
        md_fragment: `![](${resolvedHero})`,
      });
      for (const b of filtered) rawBlocks.push(b);
    }
  }

  const { markdownBody, contentSha256, sidecar, blocks } = finalizeCanonicalMarkdownBlocks(
    rawBlocks,
    params.effectiveUrl
  );

  const firstPara = blocks.find((b) => b.block_type === "paragraph" && b.plain_text.length > 0)?.plain_text;
  const desc = params.description || frontmatter.description || "";
  const rawSummary = firstPara || (desc ? cleanTextWhitespace(desc) : "") || resolvedTitle;
  const summary = rawSummary.length > 280 ? `${rawSummary.slice(0, 277).trimEnd()}...` : rawSummary;

  const rawAuthors =
    params.authors && params.authors.length > 0
      ? params.authors
      : frontmatter.authors && frontmatter.authors.length > 0
        ? frontmatter.authors
        : [];
  const authors = rawAuthors.map((a) => cleanTextWhitespace(a)).filter(Boolean);

  const qualitySignals = computeQualitySignals(rawImgCount, blocks, resolvedHero);
  const markdownVisibleText = blocks
    .filter((b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "video")
    .map((b) => b.plain_text)
    .join(" ");
  const markdownAccess =
    params.provider === "direct_markdown"
      ? null
      : classifyExtractedAccessState({
          blocks,
          effectiveUrl: params.effectiveUrl,
          qualitySignals,
          visibleBodyText: markdownVisibleText,
        });
  const classifiedAccessState =
    markdownAccess && markdownAccess.accessState !== "public_full"
      ? markdownAccess.accessState
      : undefined;
  const classifiedFallbackReason =
    classifiedAccessState && markdownAccess?.fallbackReason
      ? markdownAccess.fallbackReason
      : undefined;

  const finalBlocks = classifiedAccessState === "fetch_failed" ? [] : blocks;
  const finalQualitySignals =
    finalBlocks === blocks
      ? qualitySignals
      : computeQualitySignals(rawImgCount, finalBlocks, resolvedHero);

  return {
    title: resolvedTitle,
    authors: authors.length > 0 ? authors : cleanHost ? [cleanHost] : [],
    author_avatar_url: null,
    summary,
    hero_image_url: resolvedHero,
    published_at: parseIsoDate(params.publishedAt || frontmatter.publishedAt),
    estimated_reading_minutes:
      classifiedAccessState === "fetch_failed" ? 0 : estimateReadingMinutes(rawBlocks),
    content_format: MARKDOWN_V1_CONTENT_FORMAT,
    markdown_body: markdownBody,
    content_sha256: contentSha256,
    sidecar,
    blocks: finalBlocks,
    quality_signals: finalQualitySignals,
    extractor_provider: params.provider,
    ...(classifiedAccessState ? { access_state: classifiedAccessState } : {}),
    ...(classifiedFallbackReason ? { fallback_reason: classifiedFallbackReason } : {}),
  };
}

function mergeFallbackMetadata(
  base: WebExtractResponse,
  meta: {
    title?: string | null;
    authors?: string[];
    description?: string | null;
    heroImageUrl?: string | null;
    publishedAt?: string | null;
  },
  provider: ExtractorProvider
): WebExtractResponse {
  const mergedHero = base.hero_image_url || meta.heroImageUrl || null;
  const mergedQuality = base.quality_signals
    ? {
        ...base.quality_signals,
        has_cover_image: base.quality_signals.has_cover_image || Boolean(mergedHero),
      }
    : undefined;
  return {
    ...base,
    title: base.title || (meta.title ? cleanTextWhitespace(meta.title) : base.title),
    authors: base.authors.length > 0 ? base.authors : meta.authors && meta.authors.length > 0 ? meta.authors : base.authors,
    hero_image_url: mergedHero,
    published_at: base.published_at || parseIsoDate(meta.publishedAt),
    quality_signals: mergedQuality,
    extractor_provider: provider,
  };
}

const FXTWITTER_TIMEOUT_MS = 10_000;
const FIRECRAWL_LOCAL_TIMEOUT_MS = 15_000;
const CF_BROWSER_RUN_TIMEOUT_MS = 12_000;

const X_STATUS_HOSTS = new Set([
  "x.com",
  "www.x.com",
  "mobile.x.com",
  "twitter.com",
  "www.twitter.com",
  "mobile.twitter.com",
  "fxtwitter.com",
  "vxtwitter.com",
]);

export function parseXStatusUrl(rawUrl: string): { screenName: string; statusId: string } | null {
  try {
    const parsed = new URL(rawUrl.trim());
    const host = parsed.hostname.toLowerCase();
    if (!X_STATUS_HOSTS.has(host)) return null;
    const parts = parsed.pathname.split("/").filter(Boolean);
    const explicitStatusIdx = parts.findIndex((p) => {
      const lower = p.toLowerCase();
      return lower === "status" || lower === "statuses";
    });
    const statusIdx =
      explicitStatusIdx !== -1
        ? explicitStatusIdx
        : parts.findIndex((p) => p.toLowerCase() === "article");
    if (statusIdx === -1 || statusIdx + 1 >= parts.length) return null;
    const marker = parts[statusIdx].toLowerCase();
    if (marker === "article" && (statusIdx === 0 || parts[statusIdx - 1].toLowerCase() === "i")) return null;
    const statusId = parts[statusIdx + 1];
    if (!/^\d+$/.test(statusId)) return null;
    const screenName = statusIdx > 0 ? parts[statusIdx - 1] : "i";
    return { screenName, statusId };
  } catch {
    return null;
  }
}

export function isXStatusUrl(rawUrl: string): boolean {
  return parseXStatusUrl(rawUrl) !== null;
}

interface FxVideoVariant {
  bit_rate?: number;
  content_type?: string;
  url?: string;
}

interface FxMediaInfo {
  __typename?: string;
  original_img_url?: string;
  preview_image?: { original_img_url?: string };
  variants?: FxVideoVariant[];
}

interface FxTweetPayload {
  id?: string;
  url?: string;
  text?: string;
  created_timestamp?: number;
  author?: { name?: string; screen_name?: string; avatar_url?: string };
  media?: {
    photos?: Array<{ url?: string; altText?: string }>;
    videos?: Array<{ url?: string; thumbnail_url?: string }>;
  };
  quote?: {
    id?: string;
    url?: string;
    text?: string;
    created_timestamp?: number;
    author?: { name?: string; screen_name?: string; avatar_url?: string };
    media?: {
      photos?: Array<{ url?: string }>;
      videos?: Array<{ url?: string; thumbnail_url?: string }>;
    };
  };
  article?: {
    id?: string;
    title?: string;
    preview_text?: string;
    created_at?: string;
    cover_media?: { media_id?: string; media_info?: FxMediaInfo };
    content?: {
      blocks?: Array<{
        type?: string;
        text?: string;
        entityRanges?: Array<{ key?: number }>;
      }>;
      entityMap?: Array<{
        key?: string;
        value?: {
          type?: string;
          data?: {
            mediaItems?: Array<{ mediaId?: string }>;
            markdown?: string;
            tweetId?: string;
            tweet_id?: string;
            url?: string;
          };
        };
      }>;
    };
    media_entities?: Array<{ media_id?: string; media_info?: FxMediaInfo }>;
  };
}

function selectBestMp4Variant(variants?: FxVideoVariant[]): string | null {
  const mp4s = (variants || []).filter(
    (v) => v.content_type?.toLowerCase() === "video/mp4" && Boolean(v.url?.trim())
  );
  if (mp4s.length === 0) return null;
  const underCap = mp4s
    .filter((v) => (v.bit_rate ?? 0) <= 12_000_000)
    .sort((a, b) => (b.bit_rate ?? 0) - (a.bit_rate ?? 0));
  if (underCap[0]?.url) return underCap[0].url;
  mp4s.sort((a, b) => (b.bit_rate ?? 0) - (a.bit_rate ?? 0));
  return mp4s[0]?.url || null;
}

/**
 * Server-side free FxTwitter JSON API extractor (Issue #9 & #11, ADR-0011).
 * Mirrors `LiveWebArticleExtractor.swift` Draft.js / media / cover / quote contract.
 * Never falls back to paid TwitterAPI.io or X Official Paid API.
 */
export async function extractXPostOrArticleViaFxTwitter(
  targetUrl: string
): Promise<WebExtractResponse | null> {
  const parsedRef = parseXStatusUrl(targetUrl);
  if (!parsedRef) return null;

  const apiUrl = `https://api.fxtwitter.com/${encodeURIComponent(parsedRef.screenName)}/status/${encodeURIComponent(parsedRef.statusId)}`;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FXTWITTER_TIMEOUT_MS);

  try {
    const resp = await fetch(apiUrl, {
      method: "GET",
      signal: controller.signal,
      headers: {
        "User-Agent": "ReaderPod/1.0",
        Accept: "application/json",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return null;
    }

    const decoded = (await resp.json()) as { tweet?: FxTweetPayload };
    const tweet = decoded?.tweet;
    if (!tweet) return null;

    const screenName = (tweet.author?.screen_name || parsedRef.screenName || "i").trim();
    const authorName =
      tweet.author?.name?.trim() || (screenName && screenName !== "i" ? `@${screenName}` : "X");
    const authorAvatarUrl = tweet.author?.avatar_url?.trim() || null;
    const canonicalStatusUrl = `https://x.com/${screenName}/status/${tweet.id || parsedRef.statusId}`;

    // Case A: X Long Article (`tweet.article`)
    if (tweet.article) {
      const article = tweet.article;
      const title = cleanTextWhitespace(article.title || "") || `X Article by ${authorName}`;
      const coverUrl = article.cover_media?.media_info?.original_img_url?.trim() || null;

      const mediaLookup = new Map<string, FxMediaInfo>();
      for (const ent of article.media_entities || []) {
        if (ent.media_id && ent.media_info) {
          mediaLookup.set(ent.media_id, ent.media_info);
        }
      }
      const entityLookup = new Map<
        string,
        NonNullable<NonNullable<NonNullable<FxTweetPayload["article"]>["content"]>["entityMap"]>[number]["value"]
      >();
      for (const entry of article.content?.entityMap || []) {
        if (entry.key !== undefined && entry.value) {
          entityLookup.set(String(entry.key), entry.value);
        }
      }

      const blocks: ExtractedBlock[] = [];
      const appendBlock = async (
        blockType: ExtractedBlock["block_type"],
        text: string,
        opts: { level?: number | null; mediaRef?: string | null; poster?: string | null } = {}
      ) => {
        const pos = blocks.length;
        const seed = text || opts.mediaRef || `${blockType}-${pos}`;
        const locatorId = await computeBlockLocator(pos, seed);
        blocks.push({
          locator_id: locatorId,
          position: pos,
          block_type: blockType,
          level: opts.level ?? null,
          plain_text: text,
          media_ref: opts.mediaRef ?? null,
          ...(blockType === "video" && opts.poster ? { poster: opts.poster } : {}),
        });
      };

      if (coverUrl) {
        await appendBlock("cover", "", { mediaRef: coverUrl });
      }

      let rawImgCount = coverUrl ? 1 : 0;
      for (const draft of article.content?.blocks || []) {
        const rawType = (draft.type || "unstyled").toLowerCase();
        const rawText = draft.text || "";

        if (rawType === "atomic") {
          for (const range of draft.entityRanges || []) {
            if (range.key === undefined) continue;
            const entity = entityLookup.get(String(range.key));
            if (!entity) continue;
            const entityType = (entity.type || "").toUpperCase();
            if (entityType === "MEDIA") {
              for (const item of entity.data?.mediaItems || []) {
                const info = item.mediaId ? mediaLookup.get(item.mediaId) : undefined;
                if (!info) continue;
                const typename = info.__typename || "";
                const mp4 =
                  typename === "ApiVideo" || typename === "ApiGif"
                    ? selectBestMp4Variant(info.variants)
                    : null;
                if (mp4) {
                  const poster = info.preview_image?.original_img_url || "";
                  await appendBlock("video", poster, { mediaRef: mp4, poster });
                } else {
                  const imgUrl =
                    info.original_img_url || info.preview_image?.original_img_url || null;
                  if (imgUrl) {
                    rawImgCount += 1;
                    await appendBlock("image", "", { mediaRef: imgUrl });
                  }
                }
              }
            } else if (entityType === "TWEET") {
              const tid =
                entity.data?.tweetId?.trim() ||
                entity.data?.tweet_id?.trim() ||
                parseXStatusUrl(entity.data?.url || "")?.statusId;
              if (tid) {
                const embeddedPayload = JSON.stringify({
                  tweetID: tid,
                  authorName,
                  screenName,
                  avatarURL: authorAvatarUrl,
                  text: "View post on X",
                  tweetURL: `https://x.com/i/status/${tid}`,
                });
                await appendBlock("tweet", "View post on X", { mediaRef: embeddedPayload });
              }
            } else if (entityType === "DIVIDER") {
              await appendBlock("divider", "");
            } else if (entityType === "MARKDOWN" && entity.data?.markdown?.trim()) {
              await appendBlock("code", entity.data.markdown.trim());
            }
          }
          continue;
        }

        const trimmed = rawText.trim();
        if (!trimmed) continue;

        if (rawType === "header-one") {
          await appendBlock("heading", trimmed, { level: 1 });
        } else if (rawType === "header-two") {
          await appendBlock("heading", trimmed, { level: 2 });
        } else if (rawType === "header-three") {
          await appendBlock("heading", trimmed, { level: 3 });
        } else if (rawType === "unordered-list-item" || rawType === "ordered-list-item") {
          await appendBlock("list_item", trimmed);
        } else if (rawType === "blockquote") {
          await appendBlock("blockquote", trimmed);
        } else if (rawType === "code-block") {
          await appendBlock("code", trimmed);
        } else {
          const subParas = rawText
            .split(/\r?\n/)
            .map((p) => p.trim())
            .filter(Boolean);
          for (const para of subParas) {
            await appendBlock("paragraph", para);
          }
        }
      }

      if (blocks.length === 0) return null;

      const qualitySignals = computeQualitySignals(rawImgCount, blocks, coverUrl);
      const summary =
        cleanTextWhitespace(article.preview_text || "") ||
        blocks.find((b) => b.block_type === "paragraph")?.plain_text.slice(0, 280) ||
        "";
      const publishedAt =
        parseIsoDate(article.created_at) ||
        (typeof tweet.created_timestamp === "number"
          ? new Date(tweet.created_timestamp * 1000).toISOString()
          : null);
      const xIdentity = article.id
        ? `article:${article.id}`
        : `status:${tweet.id || parsedRef.statusId}`;
      const fxArticleMd = convertLegacyBlocksToMarkdown(blocks);

      return {
        title,
        authors: [authorName],
        author_avatar_url: authorAvatarUrl,
        summary,
        hero_image_url: coverUrl,
        published_at: publishedAt,
        estimated_reading_minutes: Math.max(1, Math.ceil(Math.max(qualitySignals.word_count, 80) / 225)),
        content_format: MARKDOWN_V1_CONTENT_FORMAT,
        markdown_body: fxArticleMd.markdown_body,
        content_sha256: fxArticleMd.content_sha256,
        sidecar: fxArticleMd.sidecar,
        blocks,
        quality_signals: qualitySignals,
        extractor_provider: "fxtwitter",
        access_state: "public_full",
        canonical_url: `https://x.com/${screenName}/article/${tweet.id || parsedRef.statusId}`,
        x_content_kind: "x_article",
        x_identity: xIdentity,
      };
    }

    // Case B: Regular X Post / Thread
    const fullText = (tweet.text || "").trim();
    const paragraphs = fullText
      .split(/\r?\n/)
      .map((p) => p.trim())
      .filter(Boolean);
    const blocks: ExtractedBlock[] = [];
    let heroUrl: string | null = null;
    let rawImgCount = 0;

    for (const para of paragraphs) {
      const pos = blocks.length;
      blocks.push({
        locator_id: await computeBlockLocator(pos, para),
        position: pos,
        block_type: "paragraph",
        level: null,
        plain_text: para,
        media_ref: null,
      });
    }
    for (const photo of tweet.media?.photos || []) {
      if (!photo.url?.trim()) continue;
      if (!heroUrl) heroUrl = photo.url.trim();
      rawImgCount += 1;
      const pos = blocks.length;
      blocks.push({
        locator_id: await computeBlockLocator(pos, photo.url.trim()),
        position: pos,
        block_type: "image",
        level: null,
        plain_text: photo.altText || "",
        media_ref: photo.url.trim(),
      });
    }
    for (const video of tweet.media?.videos || []) {
      if (!video.url?.trim()) continue;
      if (!heroUrl && video.thumbnail_url) heroUrl = video.thumbnail_url.trim();
      const pos = blocks.length;
      blocks.push({
        locator_id: await computeBlockLocator(pos, video.url.trim()),
        position: pos,
        block_type: "video",
        level: null,
        plain_text: video.thumbnail_url || "",
        media_ref: video.url.trim(),
        ...(video.thumbnail_url ? { poster: video.thumbnail_url } : {}),
      });
    }
    if (tweet.quote?.text?.trim()) {
      const qHandle = tweet.quote.author?.screen_name || "x";
      const qId = tweet.quote.id || `${parsedRef.statusId}-quote`;
      const qPayload = JSON.stringify({
        tweetID: qId,
        authorName: tweet.quote.author?.name || `@${qHandle}`,
        screenName: qHandle,
        avatarURL: tweet.quote.author?.avatar_url || null,
        text: tweet.quote.text.trim(),
        tweetURL: tweet.quote.url || `https://x.com/${qHandle}/status/${qId}`,
      });
      const pos = blocks.length;
      blocks.push({
        locator_id: await computeBlockLocator(pos, tweet.quote.text.trim()),
        position: pos,
        block_type: "tweet",
        level: null,
        plain_text: tweet.quote.text.trim(),
        media_ref: qPayload,
      });
    }

    if (blocks.length === 0) return null;

    const qualitySignals = computeQualitySignals(rawImgCount, blocks, heroUrl);
    const titleCandidate = paragraphs[0] || `Post by ${authorName}`;
    const title =
      titleCandidate.length > 90 ? `${titleCandidate.slice(0, 87)}…` : titleCandidate;
    const publishedAt =
      typeof tweet.created_timestamp === "number"
        ? new Date(tweet.created_timestamp * 1000).toISOString()
        : null;
    const fxPostMd = convertLegacyBlocksToMarkdown(blocks);

    return {
      title,
      authors: [authorName],
      author_avatar_url: authorAvatarUrl,
      summary: paragraphs[0] || "",
      hero_image_url: heroUrl,
      published_at: publishedAt,
      estimated_reading_minutes: Math.max(1, Math.ceil(Math.max(qualitySignals.word_count, 50) / 225)),
      content_format: MARKDOWN_V1_CONTENT_FORMAT,
      markdown_body: fxPostMd.markdown_body,
      content_sha256: fxPostMd.content_sha256,
      sidecar: fxPostMd.sidecar,
      blocks,
      quality_signals: qualitySignals,
      extractor_provider: "fxtwitter",
      access_state: "public_full",
      canonical_url: canonicalStatusUrl,
      x_content_kind: "x_post",
      x_identity: `status:${tweet.id || parsedRef.statusId}`,
    };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

export function isFirecrawlCloudEndpoint(rawUrl: string): boolean {
  try {
    const host = new URL(rawUrl.trim()).hostname.toLowerCase();
    return host === "api.firecrawl.dev" || host.endsWith(".firecrawl.dev");
  } catch {
    return true;
  }
}

export function resolveFirecrawlLocalScrapeUrl(localBaseUrl: string): string | null {
  const trimmed = localBaseUrl.trim();
  // Strictly prohibit cloud calls from the Firecrawl Local tier (Issue #9 & #11, ADR-0011)
  if (!trimmed || isFirecrawlCloudEndpoint(trimmed)) {
    return null;
  }
  const normalizedBase = trimmed
    .replace(/\/+$/, "")
    .replace(/\/v[12](?:\/scrape)?$/i, "");
  return `${normalizedBase}/v2/scrape`;
}

async function fetchFirecrawlLocalFallback(
  targetUrl: string,
  localBaseUrl: string,
  localToken?: string
): Promise<WebExtractResponse | null> {
  const endpoint = resolveFirecrawlLocalScrapeUrl(localBaseUrl);
  if (!endpoint) {
    return null;
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FIRECRAWL_LOCAL_TIMEOUT_MS);
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    Accept: "application/json",
  };
  const trimmedToken = (localToken || "").trim();
  if (trimmedToken) {
    headers.Authorization = `Bearer ${trimmedToken}`;
  }

  try {
    const resp = await fetch(endpoint, {
      method: "POST",
      signal: controller.signal,
      headers,
      body: JSON.stringify({
        url: targetUrl,
        formats: ["html", "markdown"],
        onlyMainContent: true,
      }),
    });
    if (!resp.ok) return null;

    const payload = (await resp.json()) as {
      data?: {
        markdown?: string;
        html?: string;
        metadata?: {
          title?: string;
          description?: string;
          author?: string;
          ogImage?: string;
          publishedTime?: string;
          sourceURL?: string;
        };
      };
    };
    const data = payload.data;
    if (!data) return null;

    const effectiveUrl = data.metadata?.sourceURL || targetUrl;
    const authors = data.metadata?.author
      ? data.metadata.author
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter(Boolean)
      : [];
    const meta = {
      title: data.metadata?.title,
      authors,
      description: data.metadata?.description,
      heroImageUrl: data.metadata?.ogImage,
      publishedAt: data.metadata?.publishedTime,
    };

    let best: WebExtractResponse | null = null;
    if (data.html?.trim()) {
      try {
        const fromHtml = await extractArticleFromHtml(data.html, effectiveUrl);
        best = mergeFallbackMetadata(fromHtml, meta, "firecrawl_local");
        if (isFactualPaywallExtraction(best)) return best;
      } catch {
        // Fall through to markdown formatter
      }
    }
    if (isThinExtraction(best) && !isFactualPaywallExtraction(best) && data.markdown?.trim()) {
      const fromMd = await buildExtractResponseFromMarkdown({
        markdown: data.markdown,
        effectiveUrl,
        provider: "firecrawl_local",
        ...meta,
      });
      best = pickRicherExtraction(best, fromMd);
    }
    return best;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchCfBrowserRunFallback(
  targetUrl: string,
  browserRunUrl: string,
  token?: string
): Promise<WebExtractResponse | null> {
  if (!browserRunUrl.trim()) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), CF_BROWSER_RUN_TIMEOUT_MS);

  try {
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      Accept: "text/html, application/json",
    };
    if (token?.trim()) {
      headers.Authorization = `Bearer ${token.trim()}`;
    }
    const resp = await fetch(browserRunUrl.trim(), {
      method: "POST",
      signal: controller.signal,
      headers,
      body: JSON.stringify({ url: targetUrl }),
    });
    if (!resp.ok) return null;

    const ct = (resp.headers.get("content-type") || "").toLowerCase();
    let html = "";
    if (ct.includes("application/json")) {
      const data = (await resp.json()) as { html?: string; result?: string };
      html = data.html || data.result || "";
    } else {
      html = await resp.text();
    }
    if (!html.trim()) return null;
    const extracted = await extractArticleFromHtml(html, targetUrl);
    return {
      ...extracted,
      extractor_provider: "cf_browser_run",
    };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchExaContentsFallback(
  targetUrl: string,
  apiKey: string
): Promise<WebExtractResponse | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXA_CONTENTS_TIMEOUT_MS);

  try {
    const resp = await fetch("https://api.exa.ai/contents", {
      method: "POST",
      signal: controller.signal,
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        "x-api-key": apiKey,
      },
      body: JSON.stringify({
        urls: [targetUrl],
        text: true,
      }),
    });
    if (!resp.ok) return null;

    const data = (await resp.json()) as {
      results?: Array<{
        url?: string;
        title?: string;
        author?: string;
        publishedDate?: string;
        image?: string;
        text?: string;
      }>;
    };
    const item = data.results?.[0];
    if (!item?.text?.trim()) return null;

    const authors = item.author
      ? item.author
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter(Boolean)
      : [];

    return buildExtractResponseFromMarkdown({
      markdown: item.text,
      effectiveUrl: item.url || targetUrl,
      provider: "exa_contents",
      title: item.title,
      authors,
      heroImageUrl: item.image,
      publishedAt: item.publishedDate,
    });
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchFirecrawlFallback(
  targetUrl: string,
  env: ExtractEnv | undefined
): Promise<WebExtractResponse | null> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured") return null;

  try {
    const response = await firecrawlFetchJson(transport, "/scrape", {
      timeoutMs: FIRECRAWL_SCRAPE_TIMEOUT_MS,
      body: {
        url: targetUrl,
        formats: ["markdown", "html"],
        onlyMainContent: true,
      },
    });
    if (!response.ok || !response.data) return null;

    const payload = response.data as {
      success?: boolean;
      data?: {
        markdown?: string;
        html?: string;
        metadata?: {
          title?: string;
          description?: string;
          author?: string;
          ogImage?: string;
          publishedTime?: string;
          sourceURL?: string;
        };
      };
    };
    const data = payload.data;
    if (!data) return null;

    const effectiveUrl = data.metadata?.sourceURL || targetUrl;
    const authors = data.metadata?.author
      ? data.metadata.author
          .split(",")
          .map((s) => cleanTextWhitespace(s))
          .filter(Boolean)
      : [];
    const meta = {
      title: data.metadata?.title,
      authors,
      description: data.metadata?.description,
      heroImageUrl: data.metadata?.ogImage,
      publishedAt: data.metadata?.publishedTime,
    };

    let best: WebExtractResponse | null = null;
    if (data.html?.trim()) {
      try {
        const fromHtml = await extractArticleFromHtml(data.html, effectiveUrl);
        best = mergeFallbackMetadata(fromHtml, meta, "firecrawl");
        if (isFactualPaywallExtraction(best)) return best;
      } catch {
        // Fall through to markdown formatter
      }
    }
    if (isThinExtraction(best) && !isFactualPaywallExtraction(best) && data.markdown?.trim()) {
      const fromMd = await buildExtractResponseFromMarkdown({
        markdown: data.markdown,
        effectiveUrl,
        provider: "firecrawl",
        ...meta,
      });
      best = pickRicherExtraction(best, fromMd);
    }
    return best;
  } catch {
    return null;
  }
}

async function fetchApifyCrawlerFallback(
  targetUrl: string,
  env: ExtractEnv
): Promise<WebExtractResponse | null> {
  const crawled = await runApifyWebsiteCrawler(targetUrl, env);
  if (!crawled) return null;

  const effectiveUrl = crawled.url || targetUrl;
  const authors = crawled.author
    ? crawled.author
        .split(",")
        .map((s) => cleanTextWhitespace(s))
        .filter(Boolean)
    : [];
  const meta = {
    title: crawled.title,
    authors,
    description: crawled.description,
    heroImageUrl: crawled.hero_image_url,
    publishedAt: crawled.published_at,
  };

  let best: WebExtractResponse | null = null;
  if (crawled.html?.trim()) {
    try {
      const fromHtml = await extractArticleFromHtml(crawled.html, effectiveUrl);
      best = mergeFallbackMetadata(fromHtml, meta, "apify_crawler");
      if (isFactualPaywallExtraction(best)) return best;
    } catch {
      // Fall through to markdown formatter
    }
  }
  if (isThinExtraction(best) && !isFactualPaywallExtraction(best) && crawled.markdown?.trim()) {
    const fromMd = await buildExtractResponseFromMarkdown({
      markdown: crawled.markdown,
      effectiveUrl,
      provider: "apify_crawler",
      ...meta,
    });
    best = pickRicherExtraction(best, fromMd);
  }
  return best;
}

function lookupPublisherDisplayName(cleanHost: string): string {
  if (PUBLISHER_DISPLAY_NAMES[cleanHost]) {
    return PUBLISHER_DISPLAY_NAMES[cleanHost];
  }
  for (const [domain, name] of Object.entries(PUBLISHER_DISPLAY_NAMES)) {
    if (cleanHost.endsWith(`.${domain}`)) {
      return name;
    }
  }
  return cleanHost || "Publisher";
}

function buildUrlResolutionSummary(res: UrlResolutionResult | null) {
  if (!res) return undefined;
  return {
    status: res.status,
    provider: res.provider,
    adapter_name: res.adapterName,
    hop_count: res.hops.length,
    cache_hit: res.cacheHit,
    latency_ms: res.latencyMs,
    credits_used: res.creditsUsed,
    fallback_reason: res.fallbackReason,
  };
}

function buildFactualPaywallHandoffResponse(
  targetUrl: string,
  status: number,
  policy: PaywallPolicyEvaluation,
  env?: ExtractEnv,
  ctx?: ExecutionContext,
  resolutionContext?: {
    originalUrl?: string | null;
    wrapperMeta?: WrapperMetadata;
    urlResolution?: UrlResolutionResult | null;
  }
): Response {
  const cleanDomain = policy.domain.replace(/^www\./, "");
  const wrapperMeta = resolutionContext?.wrapperMeta;
  const fallbackTitle = cleanFallbackTitle(targetUrl);
  const siteName = wrapperMeta?.publisher?.trim() || lookupPublisherDisplayName(cleanDomain);
  const finalTitle = wrapperMeta?.title?.trim() || fallbackTitle;
  const finalLeadExcerpt =
    wrapperMeta?.description && wrapperMeta.description.trim().length >= 20
      ? wrapperMeta.description.trim()
      : null;
  const finalHeroImageUrl = wrapperMeta?.imageUrl || null;
  const finalAccessState: "paywall_preview" | "paywall_direct" = finalLeadExcerpt
    ? "paywall_preview"
    : "paywall_direct";

  capturePostHogEvent(
    env,
    "extraction_paywall_handoff",
    {
      domain: cleanDomain,
      url: targetUrl,
      access_state: finalAccessState,
      paywall_policy: policy.paywallPolicy,
      is_paywall_allowlisted: false,
      upstream_status: status,
      has_lead_excerpt: finalLeadExcerpt !== null,
      resolved_from_wrapper: Boolean(resolutionContext?.urlResolution?.changed),
    },
    ctx
  );

  const originalUrl =
    resolutionContext?.originalUrl && resolutionContext.originalUrl !== targetUrl
      ? resolutionContext.originalUrl
      : undefined;
  const urlResolutionSummary = buildUrlResolutionSummary(resolutionContext?.urlResolution ?? null);

  return Response.json(
    {
      access_state: finalAccessState,
      fallback_reason: `http_${status}`,
      paywall_policy: policy.paywallPolicy,
      is_paywall_allowlisted: false,
      domain: cleanDomain,
      title: finalTitle,
      author: null,
      authors: [siteName],
      author_avatar_url: null,
      site_name: siteName,
      canonical_url: targetUrl,
      ...(originalUrl ? { original_url: originalUrl } : {}),
      ...(urlResolutionSummary ? { url_resolution: urlResolutionSummary } : {}),
      lead_excerpt: finalLeadExcerpt,
      summary: finalLeadExcerpt || "",
      hero_image_url: finalHeroImageUrl,
      published_at: null,
      estimated_reading_minutes: 0,
      blocks: [],
      quality_signals: computeQualitySignals(0, [], finalHeroImageUrl),
      extractor_provider: "dom_readability",
      message:
        "This article requires publisher authentication or a subscription. Open the original page in Safari to read with your subscription.",
    },
    {
      status: 200,
      headers: {
        "Cache-Control": "no-store",
      },
    }
  );
}

function buildBlocklistedResponse(
  domain: string,
  url: string,
  env?: ExtractEnv,
  ctx?: ExecutionContext
): Response {
  const cleanDomain = domain.toLowerCase().replace(/^www\./, "");
  capturePostHogEvent(
    env,
    "extraction_blocklisted",
    {
      domain: cleanDomain,
      url,
      access_state: "paywall_preview",
    },
    ctx
  );
  return Response.json(
    {
      code: "DOMAIN_BLOCKLISTED",
      access_state: "paywall_preview",
      paywall_policy: "domain_blocklisted",
      is_paywall_allowlisted: false,
      domain: cleanDomain,
      message:
        "This publication is on the extraction blocklist. Open the original page in Safari to read with your subscription.",
    },
    {
      status: 451,
      headers: {
        "Cache-Control": "no-store",
      },
    }
  );
}

function extractXHandleFromExtractedUrl(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const segs = parsed.pathname.split("/").filter(Boolean);
    if (segs.length === 0) return null;
    const handle = segs[0].replace(/^@+/, "");
    return /^[a-zA-Z0-9_]{1,15}$/.test(handle) ? handle : null;
  } catch {
    return null;
  }
}

async function hydrateExtractAuthorMetadata(
  payload: WebExtractResponse,
  effectiveUrl: string,
  requestUrl: string,
  env?: ExtractEnv,
  ctx?: ExecutionContext
): Promise<WebExtractResponse> {
  const domain = normalizeRegistryDomain(effectiveUrl);
  const rawPrimaryAuthor = Array.isArray(payload.authors) ? (payload.authors[0] || "").trim() : "";
  const handle = extractXHandleFromExtractedUrl(effectiveUrl);

  if (!domain || (!rawPrimaryAuthor && !handle)) {
    return {
      ...payload,
      author_id: payload.author_id ?? null,
      author_profile_url: payload.author_profile_url ?? null,
    };
  }

  let authorId: string | null = payload.author_id ?? null;
  let authorAvatarUrl: string | null = payload.author_avatar_url ?? null;
  let authorProfileUrl: string | null = payload.author_profile_url ?? null;

  const lookup = env?.CONTENT_BUCKET
    ? await lookupAuthorRegistry(env, {
        domain,
        authorName: rawPrimaryAuthor || undefined,
        handle: handle || undefined,
      })
    : { hit: false, record: null, isFresh: false, isStale: false, matchedBy: "none" as const };

  if (lookup.hit && lookup.record) {
    authorId = lookup.record.author_id;
    const registryAvatar = resolvePublicAvatarUrl(lookup.record, requestUrl, env);
    if (registryAvatar) {
      authorAvatarUrl = registryAvatar;
    }
    if (!authorProfileUrl && lookup.record.profile_url) {
      authorProfileUrl = lookup.record.profile_url;
    }
  } else {
    authorId =
      authorId ||
      (await computeCompositeAuthorId(domain, rawPrimaryAuthor || undefined, false, handle));
  }

  // Enqueue async Layer 1 -> Layer 2 -> Layer 3 author enrichment via ctx.waitUntil (non-blocking!)
  const shouldEnqueue =
    Boolean(env?.IMPORT_QUEUE) &&
    (!lookup.hit || !lookup.record || shouldRevalidateIncompleteAuthorRecord(lookup.record));

  if (shouldEnqueue && env?.IMPORT_QUEUE) {
    const enqueuePromise = enqueueAuthorEnrichJob(
      env,
      {
        authorId: authorId || undefined,
        domain,
        authorName: rawPrimaryAuthor,
        articleUrl: effectiveUrl,
        handle,
        trigger: "extract",
      },
      ctx
    ).catch(() => {});
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(enqueuePromise);
    } else {
      await enqueuePromise;
    }
  }

  return {
    ...payload,
    author_id: authorId,
    author_avatar_url: authorAvatarUrl,
    author_profile_url: authorProfileUrl,
  };
}

function scheduleExtractPublisherBrandHook(
  payload: Pick<WebExtractResponse, "theme_color" | "site_name">,
  effectiveUrl: string,
  env?: ExtractEnv,
  ctx?: ExecutionContext
): Promise<void> {
  if (!env?.CONTENT_BUCKET) return Promise.resolve();
  const domain = normalizePublisherDomain(null, effectiveUrl);
  if (!domain) return Promise.resolve();

  const task = seedOrEnqueuePublisherBrandFromExtract(
    env,
    {
      domain,
      themeColorHex: payload.theme_color ?? null,
      siteName: payload.site_name ?? null,
    },
    ctx
  ).catch(() => {});

  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(task);
    return Promise.resolve();
  }
  return task;
}

export function withheldReading(allowed: false | null) {
  return Response.json({
    code: allowed === null ? "READING_UNAVAILABLE" : "NO_PUBLIC_BODY",
  }, { status: allowed === null ? 503 : 404, headers: {
    "Cache-Control": "private, no-store", "X-Discover-Reading": "withheld",
  } });
}

export async function handleWebExtract(
  request: Request,
  env?: ExtractEnv,
  ctx?: ExecutionContext,
  existingImport?: (url: string) => Promise<Response | null>,
  didImportFallbackStart?: () => boolean,
  storedOnly = false
): Promise<Response> {
  try {
    const body = (await request.json()) as {
      url?: string;
      html?: string;
      force_refresh?: boolean;
      context?: "discover" | "reader" | "import" | "manual_reextract";
      visibility_zone?: string;
      privacy_zone?: string;
    };
    const isDiscoverContext = body.context === "discover";
    const isPrivate = isPrivateVisibilityZone(body.visibility_zone, body.privacy_zone);
    const rawUrl = (body.url || "").trim();
    if (!rawUrl) {
      return Response.json({ code: "INVALID_REQUEST", message: "url is required" }, { status: 400 });
    }

    let parsedUrl: URL;
    try {
      parsedUrl = new URL(rawUrl);
    } catch {
      return Response.json({ code: "INVALID_URL", message: "Invalid url format" }, { status: 400 });
    }

    if (isDiscoverContext && discoverOwnerPaywallHeld(parsedUrl.hostname)) {
      return Response.json({ code: "NO_PUBLIC_BODY" }, { status: 404, headers: { "Cache-Control": "no-store" } });
    }

    if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") {
      return Response.json({ code: "INVALID_URL", message: "Only http and https URLs are supported" }, { status: 400 });
    }

    const suppliedHtml = typeof body.html === "string" ? body.html : "";
    let effectiveUrl = parsedUrl.toString();

    if (!suppliedHtml.trim() && isPrivateOrBlockedHost(parsedUrl.hostname)) {
      return Response.json({ code: "FORBIDDEN_HOST", message: "Private or loopback host is not allowed" }, { status: 400 });
    }

    // Enforce Admin Blocklist BEFORE any scraping/Firecrawl/Exa/Apify calls
    let activePolicy = evaluatePaywallPolicy(parsedUrl.hostname, env);
    if (activePolicy.decision === "blocklisted") {
      return buildBlocklistedResponse(parsedUrl.hostname, effectiveUrl, env, ctx);
    }
    let publication: ReturnType<typeof publishedReading> | undefined;
    const storedResponse = async (target: string) => {
      if (isBlocklistedDomain(target, env?.EXTRACTION_DOMAIN_BLOCKLIST, env?.EXTRACTION_BLOCKLIST_EXTRA)) {
        return buildBlocklistedResponse(extractNormalizedHostname(target), target, env, ctx);
      }
      if (isDiscoverContext && discoverOwnerPaywallUrl(target)) {
        return env?.DISCOVER_PUBLIC_READING === "true"
          ? withheldReading(false)
          : Response.json({ code: "NO_PUBLIC_BODY" }, { status: 404, headers: { "Cache-Control": "no-store" } });
      }
      if (env?.DISCOVER_PUBLIC_READING === "true" && !isPrivate && !discoverOwnerPaywallUrl(target)) {
        const automatic = usesPublishedReadingCatalog(env);
        // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
        const url = automatic && !isDiscoverContext ? canonicalizeUrl(target) ?? target : target;
        if (automatic ? publicArticleUrl(url) : reviewedArticle(url)) {
          try {
            const current = automatic ? await (publication ??= publishedReading(env)) : null;
            if (automatic && !current) return withheldReading(null);
            const digest = readingDigest(url);
            if (current?.withdrawn_article_digests?.includes(digest) || current?.unproved_prior_approvals?.[digest]) {
              return withheldReading(false);
            }
            const row = current?.items.find(item => item.canonical_url === url) ??
              (!isDiscoverContext ? current?.items.find(item => item.canonical_url === url + "/") : undefined);
            const storedUrl = row?.canonical_url ?? url;
            const key = readingKey(storedUrl);
            const stored = await env.CONTENT_BUCKET?.get(key);
            if (automatic && stored && !row) return withheldReading(false);
            if (!stored && row) return withheldReading(null);
            if (stored) {
              const article = await stored.json<WebExtractResponse>().catch(() => null);
              if ((stored.key && stored.key !== key) || !matchesReadingBody(stored.uploaded, row) ||
                  !(automatic ? validPublicText(article, storedUrl)
                    : article?.canonical_url === url && article.access_state === "public_full" && article.blocks?.length)) {
                return withheldReading(false);
              }
              if (automatic) {
                const { bodyAuthority } = await import("./serving-authority");
                const allowed = await bodyAuthority(env, current, storedUrl);
                if (!allowed) return withheldReading(allowed);
              }
              return Response.json(article, { headers: { "Cache-Control": "private, no-store", "X-Discover-Reading": "verified" } });
            }
          } catch {
            return withheldReading(null);
          }
        }
        if (isDiscoverContext) return Response.json({ code: "NO_PUBLIC_BODY" }, { status: 404 });
      }

      return body.context === "import" && existingImport ? existingImport(target) : null;
    };

    const prior = await storedResponse(rawUrl);
    if (prior) return prior;
    // Internal rights-only probe: absent publication evidence is not permission
    // to resolve redirects, scrape, consult providers, or write extraction cache.
    if (storedOnly) return new Response(null, { status: 204 });
    let redirected: Response | null = null;
    const checked = new Set([effectiveUrl]);
    const stopAtStoredTarget = async (target: string) => {
      if (didImportFallbackStart?.()) return true;
      if (checked.has(target)) return false;
      checked.add(target);
      redirected = await storedResponse(target);
      return redirected !== null;
    };

    // Unified URL Resolution Stage (Issue #37):
    // Resolves HTTP 301/302/303/307/308 redirects, meta-refresh, Apple News 200 interstitials,
    // and Techmeme permalinks BEFORE content extraction, using free-first native fetch + HTMLRewriter
    // with gated Firecrawl fallback ONLY on adapter failure.
    // Skipped for supplied HTML and X/Twitter status URLs (handled by free FxTwitter adapter).
    let urlResolution: UrlResolutionResult | null = null;
    if (!suppliedHtml.trim() && !isXStatusUrl(effectiveUrl)) {
      urlResolution = await resolveCanonicalUrl(effectiveUrl, env, ctx, {
        forceRefresh: body.force_refresh,
        context: body.context,
        stopAtStoredTarget,
      });

      // An in-flight resolver may finish after this import handed off to Django.
      // Do not start a new publisher or provider phase from the abandoned result.
      if (didImportFallbackStart?.()) return new Response(null, { status: 499 });
      if (redirected) return redirected;

      if (urlResolution.status === "blocked") {
        return Response.json(
          {
            code: "FORBIDDEN_HOST",
            message: "Target URL or redirect chain is blocked by security policy",
            fallback_reason: urlResolution.fallbackReason,
            url_resolution: buildUrlResolutionSummary(urlResolution),
          },
          { status: 400 }
        );
      }

      const isAdapterWrapperFailure =
        (urlResolution.status === "unresolved" || urlResolution.status === "failed") &&
        (urlResolution.interstitialDetected || Boolean(urlResolution.adapterName));
      if (isAdapterWrapperFailure && urlResolution.status === "failed") {
        return Response.json(
          {
            code: "URL_RESOLUTION_FAILED",
            message: "Wrapper resolution failed before extraction; retry the import instead of storing empty content.",
            fallback_reason: urlResolution.fallbackReason || "resolver_failed",
            url_resolution: buildUrlResolutionSummary(urlResolution),
          },
          { status: 502, headers: { "Cache-Control": "no-store" } }
        );
      }
      if (isAdapterWrapperFailure) {
        const wrapperTitle =
          urlResolution.wrapperMeta?.title?.trim() || cleanFallbackTitle(effectiveUrl);
        const wrapperPublisher = urlResolution.wrapperMeta?.publisher?.trim() || null;
        return Response.json(
          {
            title: wrapperTitle,
            authors: wrapperPublisher ? [wrapperPublisher] : [],
            site_name: wrapperPublisher,
            author_avatar_url: null,
            summary:
              urlResolution.wrapperMeta?.description?.trim() ||
              "Unable to resolve the original publisher article from this wrapper link.",
            hero_image_url: urlResolution.wrapperMeta?.imageUrl || null,
            published_at: null,
            estimated_reading_minutes: 0,
            blocks: [],
            quality_signals: computeQualitySignals(0, [], urlResolution.wrapperMeta?.imageUrl || null),
            access_state: "fetch_failed",
            fallback_reason: urlResolution.fallbackReason || "interstitial_unresolved",
            paywall_policy: activePolicy.paywallPolicy,
            is_paywall_allowlisted: activePolicy.isPaywallAllowlisted,
            canonical_url: effectiveUrl,
            original_url: rawUrl,
            url_resolution: buildUrlResolutionSummary(urlResolution),
          },
          {
            status: 200,
            headers: { "Cache-Control": "no-store" },
          }
        );
      }

      if (urlResolution.status === "resolved" && urlResolution.changed) {
        effectiveUrl = urlResolution.resolvedUrl;
        parsedUrl = new URL(effectiveUrl);
        // Cached resolutions and adapters can name a target without a network hop.
        if (await stopAtStoredTarget(effectiveUrl)) return redirected ?? new Response(null, {status:499});

        // Re-evaluate blocklist & Discover owner-paywall policy on the RESOLVED publisher domain
        if (isDiscoverContext && discoverOwnerPaywallHeld(parsedUrl.hostname)) {
          return Response.json({ code: "NO_PUBLIC_BODY" }, { status: 404, headers: { "Cache-Control": "no-store" } });
        }
        activePolicy = evaluatePaywallPolicy(parsedUrl.hostname, env);
        if (activePolicy.decision === "blocklisted") {
          return buildBlocklistedResponse(parsedUrl.hostname, effectiveUrl, env, ctx);
        }
      }
    }

    // Zone A Shared R2 Extraction Cache v6 (markdown_v1 single envelope; bypassed on force_refresh, supplied html, or Zone B/C private)
    const bucket = env?.CONTENT_BUCKET;
    let extractCacheKey: string | null = null;
    if (bucket && !suppliedHtml.trim() && !isPrivate) {
      const normalizedKeyUrl = canonicalizeUrlForExtractCache(effectiveUrl);
      const urlHash = await sha256Hex(normalizedKeyUrl);
      extractCacheKey = `cache/extract/v6/${urlHash}.json`;
      if (body.force_refresh !== true) {
        try {
          const cachedObj = await bucket.get(extractCacheKey);
          if (cachedObj) {
            const cachedPayload = (await cachedObj.json()) as WebExtractResponse & {
              _cached_at?: number;
            };
            const cachedAt = typeof cachedPayload._cached_at === "number" ? cachedPayload._cached_at : 0;
            const isFresh = cachedAt > 0 && Date.now() - cachedAt < EXTRACT_R2_CACHE_TTL_MS;
            if (
              isFresh &&
              cachedPayload.access_state !== "paywall_preview" &&
              cachedPayload.access_state !== "fetch_failed" &&
              Array.isArray(cachedPayload.blocks) &&
              cachedPayload.blocks.length > 0
            ) {
              const hydratedCached = await hydrateExtractAuthorMetadata(
                cachedPayload,
                cachedPayload.canonical_url || effectiveUrl,
                request.url,
                env,
                ctx
              );
              await scheduleExtractPublisherBrandHook(
                hydratedCached,
                cachedPayload.canonical_url || effectiveUrl,
                env,
                ctx
              );
              return Response.json(
                {
                  ...hydratedCached,
                  ...(rawUrl !== effectiveUrl ? { original_url: rawUrl } : {}),
                  ...(urlResolution ? { url_resolution: buildUrlResolutionSummary(urlResolution) } : {}),
                },
                {
                  status: 200,
                  headers: {
                    "Cache-Control": "public, max-age=300",
                    "X-ReaderPod-Cache": "HIT",
                  },
                }
              );
            }
          }
        } catch {
          // Cache read failure falls through cleanly to live extraction
        }
      }
    }

    // Stage 1a: Free FxTwitter server-side adapter for X Posts & X Long Articles (Issue #9/#11, ADR-0011)
    if (!suppliedHtml.trim() && isXStatusUrl(effectiveUrl)) {
      const fxResult = await extractXPostOrArticleViaFxTwitter(effectiveUrl);
      if (!fxResult) {
        // Free-first rule: NEVER auto-fallback to paid TwitterAPI.io, X Paid API, Firecrawl Cloud, or Apify.
        return Response.json(
          {
            code: "FXTWITTER_UNAVAILABLE",
            message: "Unable to extract X post/article via free FxTwitter API; paid X API fallback is disabled.",
            skipped_providers: ["twitterapi_io", "x_paid_api", "exa_contents", "firecrawl", "apify_crawler"],
          },
          { status: 502, headers: { "Cache-Control": "no-store" } }
        );
      }
      const fxPayload: WebExtractResponse = await hydrateExtractAuthorMetadata(
        {
          ...fxResult,
          paywall_policy: activePolicy.paywallPolicy,
          is_paywall_allowlisted: activePolicy.isPaywallAllowlisted,
        },
        effectiveUrl,
        request.url,
        env,
        ctx
      );
      if (bucket && extractCacheKey && fxPayload.blocks.length > 0) {
        await scheduleR2Write(
          ctx,
          bucket.put(
            extractCacheKey,
            JSON.stringify({ ...fxPayload, _cached_at: Date.now() }),
            { httpMetadata: { contentType: "application/json; charset=utf-8" } }
          )
        );
      }
      return Response.json(fxPayload, {
        status: 200,
        headers: {
          "Cache-Control": "no-store",
          "X-ReaderPod-Cache": "MISS",
        },
      });
    }

    // Stage 1b: Single-fetch direct Markdown (`text/markdown`) or Defuddle/Readability DOM -> Markdown extractor
    let stage1Result: WebExtractResponse | null = null;
    let stage1Error: unknown = null;
    const alreadyUsedFirecrawlInResolver =
      Boolean(urlResolution?.firecrawlScrapeData) || (urlResolution?.creditsUsed ?? 0) > 0;

    try {
      let html = suppliedHtml;
      let fetchedContentType = "";
      if (!html.trim() && urlResolution?.firecrawlScrapeData) {
        // Reuse Firecrawl scrape data already fetched during URL resolution to avoid double-billing!
        const fcData = urlResolution.firecrawlScrapeData;
        const fcMeta = fcData.metadata || {};
        const typedMeta = {
          title: typeof fcMeta.title === "string" ? fcMeta.title : null,
          authors: typeof fcMeta.author === "string" ? [fcMeta.author] : undefined,
          description: typeof fcMeta.description === "string" ? fcMeta.description : null,
          heroImageUrl: typeof fcMeta.ogImage === "string" ? fcMeta.ogImage : null,
          publishedAt: typeof fcMeta.publishedTime === "string" ? fcMeta.publishedTime : null,
        };
        if (typeof fcData.html === "string" && fcData.html.trim().length > 0) {
          const fromHtml = await extractArticleFromHtml(fcData.html, effectiveUrl);
          stage1Result = mergeFallbackMetadata(fromHtml, typedMeta, "firecrawl");
        } else if (typeof fcData.markdown === "string" && fcData.markdown.trim().length > 0) {
          stage1Result = await buildExtractResponseFromMarkdown({
            markdown: fcData.markdown,
            effectiveUrl,
            provider: "firecrawl",
            title: typedMeta.title,
            authors: typedMeta.authors,
            description: typedMeta.description,
            heroImageUrl: typedMeta.heroImageUrl,
          });
        }
      }

      if (!stage1Result) {
        if (!html.trim()) {
          const resolverHttpMatch =
            urlResolution?.status === "failed" &&
            !urlResolution.cacheHit &&
            !parsedUrl.hostname.toLowerCase().includes("weixin.qq.com")
              ? /^http_(401|402|403|404|410)$/.exec(urlResolution.fallbackReason || "")
              : null;
          if (resolverHttpMatch) {
            throw new HttpStatusError(Number.parseInt(resolverHttpMatch[1], 10));
          }
          // Reuse HTML or direct text/markdown prefetched by the URL resolver when not truncated at the 512KB cap
          if (
            urlResolution?.prefetchedHtml &&
            urlResolution.prefetchedHtml.length > 0 &&
            urlResolution.prefetchedHtml.length < URL_RESOLVER_MAX_HTML_BYTES - 1024
          ) {
            html = urlResolution.prefetchedHtml;
            fetchedContentType = urlResolution.prefetchedContentType || "";
          } else {
            const fetched = await fetchHtmlWithTimeout(effectiveUrl);
            html = fetched.html;
            effectiveUrl = fetched.effectiveUrl;
            fetchedContentType = fetched.contentType;

            // Re-evaluate blocklist & Discover owner-paywall policy after redirects
            const redirectedHost = extractNormalizedHostname(effectiveUrl);
            if (isDiscoverContext && discoverOwnerPaywallHeld(redirectedHost)) {
              return Response.json({ code: "NO_PUBLIC_BODY" }, { status: 404, headers: { "Cache-Control": "no-store" } });
            }
            activePolicy = evaluatePaywallPolicy(redirectedHost, env);
            if (activePolicy.decision === "blocklisted") {
              return buildBlocklistedResponse(redirectedHost, effectiveUrl, env, ctx);
            }
          }
        }

        if (!suppliedHtml.trim() && isDirectMarkdownResponse(fetchedContentType, html)) {
          const directMd = await buildExtractResponseFromMarkdown({
            markdown: html,
            effectiveUrl,
            provider: "direct_markdown",
          });
          if (directMd) {
            stage1Result = directMd;
          }
        }
      }

      if (!stage1Result) {
        // Reject RSS/Atom XML payloads so clients fall back to feed parser
        const headSnippet = html.slice(0, 600).trim().toLowerCase();
        if (
          (headSnippet.startsWith("<?xml") || headSnippet.startsWith("<rss") || headSnippet.startsWith("<feed")) &&
          (headSnippet.includes("<rss") || headSnippet.includes("<feed") || headSnippet.includes("<channel"))
        ) {
          return Response.json(
            { code: "UNSUPPORTED_CONTENT_TYPE", message: "RSS/Atom feed should be parsed by feed extractor" },
            { status: 422 }
          );
        }

        const domExtracted = await extractArticleFromHtml(
          html,
          effectiveUrl,
          false,
          Boolean(suppliedHtml.trim()) && isPrivate
        );
        stage1Result = {
          ...domExtracted,
          extractor_provider: domExtracted.extractor_provider ?? "dom_readability",
        };
      }
    } catch (err) {
      if (err instanceof UnsupportedContentTypeError) {
        throw err;
      }
      stage1Error = err;
    }

    // Free-First Lawful Fallback Waterfall (Issue #9/#11, ADR-0011):
    //   Stage 1: Workers fetch + Readability DOM
    //   Stage 2a: Firecrawl Local (on-demand Linux Container; cloud api.firecrawl.dev strictly rejected)
    //   Stage 2b: Cloudflare Browser Run (bounded dynamic rendering when configured)
    //   Stage 3 (Paid Cloud Fallback): DISABLED BY DEFAULT; requires ALLOW_PAID_EXTRACTION_FALLBACK=true
    //            and NEVER executes for Discover context.
    let bestResult: WebExtractResponse | null = stage1Result;
    const skippedProviders: string[] = [];

    const isHardAuthOrPaymentDenial =
      stage1Error instanceof HttpStatusError &&
      (stage1Error.status === 401 || stage1Error.status === 402);

    if (
      isThinExtraction(bestResult) &&
      !suppliedHtml.trim() &&
      !isHardAuthOrPaymentDenial &&
      !isFactualPaywallExtraction(bestResult)
    ) {
      // Stage 2a: Firecrawl Local v2 (non-cloud container only)
      const firecrawlLocalUrl = (env?.FIRECRAWL_LOCAL_URL || "").trim();
      if (!firecrawlLocalUrl || isFirecrawlCloudEndpoint(firecrawlLocalUrl)) {
        skippedProviders.push("firecrawl_local");
      } else {
        const localResult = await fetchFirecrawlLocalFallback(
          effectiveUrl,
          firecrawlLocalUrl,
          env?.FIRECRAWL_LOCAL_TOKEN
        );
        bestResult = pickRicherExtraction(bestResult, localResult);
      }

      // Stage 2b: Cloudflare Browser Run (bounded dynamic rendering)
      if (isThinExtraction(bestResult) && !isFactualPaywallExtraction(bestResult)) {
        const browserRunUrl = (env?.CF_BROWSER_RUN_URL || "").trim();
        const browserGate = browserRunUrl
          ? admitEdgeExtractionFallback(env, {
              skuId: "cloudflare:browser_run",
              isDiscoverContext,
              allowPaidExtractionFallback:
                (env?.ALLOW_PAID_EXTRACTION_FALLBACK || "").trim().toLowerCase() === "true",
              endpoint: browserRunUrl,
            })
          : { allowed: false as const, handle: undefined };
        if (!browserRunUrl || !browserGate.allowed) {
          skippedProviders.push("cf_browser_run");
        } else {
          let browserSucceeded = false;
          try {
            const browserResult = await fetchCfBrowserRunFallback(
              effectiveUrl,
              browserRunUrl,
              env?.CF_BROWSER_RUN_TOKEN
            );
            browserSucceeded = browserResult !== null;
            bestResult = pickRicherExtraction(bestResult, browserResult);
          } finally {
            reconcileEdgeAdmission(browserGate.handle, {
              actualUnits: browserSucceeded ? 1 : undefined,
              succeeded: browserSucceeded,
              cancelled: !browserSucceeded,
              reason: browserSucceeded ? "cf_browser_run_ok" : "cf_browser_run_failed",
            });
          }
        }
      }

      // Stage 3: Paid Cloud Fallback — fail-closed by default via Gate D Edge budget guard
      const allowPaidCloudFallback =
        !isDiscoverContext &&
        (env?.ALLOW_PAID_EXTRACTION_FALLBACK || "").trim().toLowerCase() === "true";

      if (isThinExtraction(bestResult) && !isFactualPaywallExtraction(bestResult)) {
        if (!allowPaidCloudFallback) {
          skippedProviders.push("exa_contents", "firecrawl", "apify_crawler");
        } else {
          const exaKey = (env?.EXA_API_KEY || "").trim();
          const exaGate = exaKey
            ? admitEdgeExtractionFallback(env, {
                skuId: "exa:search",
                isDiscoverContext,
                allowPaidExtractionFallback: allowPaidCloudFallback,
              })
            : { allowed: false as const };
          if (!exaKey || !exaGate.allowed) {
            skippedProviders.push("exa_contents");
          } else {
            const exaResult = await fetchExaContentsFallback(effectiveUrl, exaKey);
            bestResult = pickRicherExtraction(bestResult, exaResult);
          }

          if (isThinExtraction(bestResult) && !isFactualPaywallExtraction(bestResult)) {
            const firecrawlTransport = resolveFirecrawlTransport(env);
            const firecrawlEndpoint = firecrawlTransport.baseUrl
              ? `${firecrawlTransport.baseUrl}/scrape`
              : undefined;
            const firecrawlGate =
              firecrawlTransport.mode !== "unconfigured" && !alreadyUsedFirecrawlInResolver
                ? admitEdgeExtractionFallback(env, {
                    skuId: "firecrawl:cloud",
                    isDiscoverContext,
                    allowPaidExtractionFallback: allowPaidCloudFallback,
                    endpoint: firecrawlEndpoint,
                  })
                : { allowed: false as const, handle: undefined };
            if (firecrawlTransport.mode === "unconfigured" || alreadyUsedFirecrawlInResolver || !firecrawlGate.allowed) {
              skippedProviders.push("firecrawl");
            } else {
              let firecrawlSucceeded = false;
              try {
                const firecrawlResult = await fetchFirecrawlFallback(effectiveUrl, env);
                firecrawlSucceeded = firecrawlResult !== null;
                bestResult = pickRicherExtraction(bestResult, firecrawlResult);
              } finally {
                reconcileEdgeAdmission(firecrawlGate.handle, {
                  actualUnits: firecrawlSucceeded ? 1 : undefined,
                  succeeded: firecrawlSucceeded,
                  cancelled: !firecrawlSucceeded,
                  reason: firecrawlSucceeded ? "firecrawl_extract_ok" : "firecrawl_extract_failed",
                });
              }
            }
          }

          if (isThinExtraction(bestResult) && !isFactualPaywallExtraction(bestResult)) {
            const apifyToken = (env?.APIFY_API_TOKEN || "").trim();
            const apifyGate = apifyToken
              ? admitEdgeExtractionFallback(env, {
                  skuId: "apify:actor",
                  isDiscoverContext,
                  allowPaidExtractionFallback: allowPaidCloudFallback,
                })
              : { allowed: false };
            if (!apifyToken || !apifyGate.allowed) {
              skippedProviders.push("apify_crawler");
            } else {
              const apifyResult = await fetchApifyCrawlerFallback(effectiveUrl, env!);
              bestResult = pickRicherExtraction(bestResult, apifyResult);
            }
          }
        }
      }
    }

    if (!bestResult) {
      if (stage1Error instanceof HttpStatusError) {
        if (
          (stage1Error.status === 401 || stage1Error.status === 402) &&
          !isDiscoverContext &&
          body.context !== "manual_reextract"
        ) {
          return buildFactualPaywallHandoffResponse(
            effectiveUrl,
            stage1Error.status,
            activePolicy,
            env,
            ctx,
            {
              originalUrl: rawUrl,
              wrapperMeta: urlResolution?.wrapperMeta,
              urlResolution,
            }
          );
        }
        return buildUpstreamHttpErrorResponse(stage1Error, skippedProviders);
      }
      throw stage1Error ?? new Error("Extraction failed across all configured providers");
    }

    const qualitySignals =
      bestResult.quality_signals ??
      computeQualitySignals(0, bestResult.blocks, bestResult.hero_image_url);
    let resolvedAccessState = bestResult.access_state ?? "public_full";
    let resolvedFallbackReason = bestResult.fallback_reason ?? null;
    if (
      !bestResult.access_state &&
      resolvedAccessState === "public_full" &&
      bestResult.content_type !== "video" &&
      bestResult.extractor_provider !== "direct_markdown" &&
      isThinExtraction(bestResult)
    ) {
      resolvedAccessState = "partial_extraction";
      resolvedFallbackReason = resolvedFallbackReason || "http200_incomplete";
    }

    let suggestedTags: string[] = [];
    if (
      !isPrivate &&
      !isDiscoverContext &&
      resolvedAccessState === "public_full" &&
      (activePolicy.decision === "open" || activePolicy.decision === "allowlisted_paywall") &&
      (env?.CF_AIG_TOKEN || "").trim().length > 0
    ) {
      const textExcerpt = bestResult.blocks
        .filter((b) => b.block_type !== "image" && b.block_type !== "cover" && b.block_type !== "video")
        .map((b) => b.plain_text)
        .filter(Boolean)
        .join("\n")
        .slice(0, 1200);
      const classification = await classifyArticleTopics(
        {
          title: bestResult.title,
          content: textExcerpt || bestResult.summary,
          summary: bestResult.summary,
          url: effectiveUrl,
        },
        env,
        { timeoutMs: 1100 }
      );
      if (classification.status === "ok" && classification.tags.length > 0) {
        suggestedTags = classification.tags;
      }
    }

    const urlResolutionSummary = buildUrlResolutionSummary(urlResolution);
    const finalPayload: WebExtractResponse = await hydrateExtractAuthorMetadata(
      {
        ...bestResult,
        quality_signals: qualitySignals,
        canonical_url: bestResult.canonical_url || effectiveUrl,
        ...(rawUrl !== effectiveUrl ? { original_url: rawUrl } : {}),
        ...(urlResolutionSummary ? { url_resolution: urlResolutionSummary } : {}),
        access_state: resolvedAccessState,
        ...(resolvedFallbackReason ? { fallback_reason: resolvedFallbackReason } : {}),
        paywall_policy: activePolicy.paywallPolicy,
        is_paywall_allowlisted: activePolicy.isPaywallAllowlisted,
        extractor_provider: bestResult.extractor_provider || "dom_readability",
        ...(skippedProviders.length > 0 ? { skipped_providers: skippedProviders } : {}),
        ...(suggestedTags.length > 0 ? { suggested_tags: suggestedTags } : {}),
      },
      effectiveUrl,
      request.url,
      env,
      ctx
    );

    const domain = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");
    if (
      !isPrivate &&
      resolvedAccessState === "public_full" &&
      qualitySignals.raw_img_count > 0 &&
      qualitySignals.extracted_image_count === 0 &&
      !qualitySignals.has_cover_image
    ) {
      capturePostHogEvent(
        env,
        "extraction_image_drop",
        {
          domain,
          url: effectiveUrl,
          raw_img_count: qualitySignals.raw_img_count,
          word_count: qualitySignals.word_count,
          extractor_provider: finalPayload.extractor_provider,
        },
        ctx
      );
    }

    const hasCoverBlock = finalPayload.blocks.some(
      (b) =>
        b.block_type === "cover" ||
        (b.block_type === "video" && Boolean(b.media_ref || b.image_url || b.poster))
    );
    if (!isPrivate && resolvedAccessState === "public_full" && !finalPayload.hero_image_url && !hasCoverBlock) {
      capturePostHogEvent(
        env,
        "article_cover_missing",
        {
          domain,
          url: effectiveUrl,
          has_inline_images: finalPayload.blocks.some((b) => b.block_type === "image"),
          block_count: finalPayload.blocks.length,
          extractor_provider: finalPayload.extractor_provider,
        },
        ctx
      );
    }

    if (
      bucket &&
      extractCacheKey &&
      !suppliedHtml.trim() &&
      finalPayload.access_state === "public_full" &&
      finalPayload.blocks.length > 0
    ) {
      const cacheRecord = {
        ...finalPayload,
        _cached_at: Date.now(),
      };
      await scheduleR2Write(
        ctx,
        bucket.put(extractCacheKey, JSON.stringify(cacheRecord), {
          httpMetadata: { contentType: "application/json; charset=utf-8" },
        })
      );
    }

    // Lazy Publisher Brand Registry V2 hook (ADR-0021 Path B): seed Layer 0 first-party theme_color/site_name
    // and enqueue async logo/brand enrichment without adding latency to `/v1/extract`.
    if (!isPrivate) {
      await scheduleExtractPublisherBrandHook(finalPayload, effectiveUrl, env, ctx);
    }

    return Response.json(finalPayload, {
      status: 200,
      headers: {
        "Cache-Control": isPrivate ? "private, no-store" : "no-store",
        "X-ReaderPod-Cache": isPrivate ? "BYPASS" : "MISS",
      },
    });
  } catch (err) {
    if (err instanceof HttpStatusError) {
      return buildUpstreamHttpErrorResponse(err);
    }
    if (err instanceof UnsupportedContentTypeError) {
      return Response.json(
        {
          code: "UNSUPPORTED_CONTENT_TYPE",
          error_category: "unsupported_content_type",
          access_state: "unsupported_format",
          content_type: err.contentType,
          message: err.message,
        },
        { status: 422 }
      );
    }
    return Response.json(
      { code: "EXTRACT_ERROR", message: err instanceof Error ? err.message : String(err) },
      { status: 502 }
    );
  }
}
