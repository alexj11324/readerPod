// Author Registry V2 Edge Worker Orchestrator
// Three-Layer Architecture (ADR-0020 & AGENTS.md D9):
//   - Fast Read-Through (<100ms): Layer 3 R2 Author Registry first with 24h TTL + SWR
//   - Layer 1 (author-rsshub.ts): Open-source RSSHub / RSSHub Radar / Native RSS, Atom & JSON Feed
//   - Layer 2 (author-firecrawl.ts): Firecrawl Cloud unified fallback (Search/Scrape/Map/Batch/Crawl/Monitor)
//     ONLY when Layer 1 is unsupported or returns insufficient data (missing avatar OR < 20 textual works)
//   - Layer 3 (author-registry.ts): Deterministic UUID v5 author_id, strict multi-author key isolation,
//     R2 Avatar Mirror/CDN, Jev is_same_person disambiguation, Django Postgres sync, Async IMPORT_QUEUE
//
// ZERO hardcoded editorial publication domain lists, ZERO Exa calls, ZERO Firecrawl Local calls,
// ZERO per-publisher API clients.

import { parseHTML } from "linkedom/worker";
import { parseCanonicalFeed, type CanonicalFeedEntry } from "./feed-parser";
import { sha256Hex } from "./r2-cache";
import { sanitizeArticleUrlForPersistence } from "./author-url";
import { lookupWikidataAuthorIdentity, type WikidataAuthorIdentity } from "./author-identity";
import {
  buildAuthorSlug,
  discoverAlternateFeedUrlsFromHtml,
  discoverAuthorViaLayer1,
  fetchAndParseFeed,
  feedChannelMetadataBelongsToAuthor,
  feedUrlMatchesProfilePrefix,
  isAuthorScopedFeedUrl,
  isFeedAuthoredByTarget,
  isXTimelineRssHubRoute,
  mergeLayer1AuthorDiscoveryResults,
  parseFeedDocument,
  type Layer1Article,
  type Layer1AuthorDiscoveryResult,
  type ParsedFeedDocument,
  type RssHubEnv,
} from "./author-rsshub";
import {
  FIRECRAWL_TRIGGER_MIN_ARTICLES,
  enrichAuthorViaFirecrawl,
  fetchNextAuthorArchivePagesViaFirecrawl,
  hasExplicitAuthorAttribution,
  isCleanAuthorWorkItem,
  isHighPrecisionEditorialArchiveUrl,
  isBookReviewAboutAuthor,
  isFirecrawlConfigured,
  shouldTriggerFirecrawlFallback,
  verifyCrossWebCandidatesWithJev,
  type FirecrawlAuthorArticle,
  type FirecrawlEnv,
} from "./author-firecrawl";
import { isOriginThrottleOpen, noteOriginHttpResult, withOriginConcurrency } from "./origin-throttle";
import { validateSafePublicHttpUrl } from "./url-safety";
import {
  decodeGoogleNewsArticleUrlDirect,
  decodeGoogleNewsTargetsBatch,
  fetchGoogleNewsDecodeParams,
  isGoogleNewsArticleUrl,
} from "./google-news";
import {
  AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
  AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  authorRegistryByIdKey,
  canonicalizeIdentityUrl,
  DEFAULT_AUTHOR_PAGE_SIZE,
  MAX_AUTHOR_PAGE_SIZE,
  MAX_PERSISTED_AUTHOR_ARTICLES,
  canonicalizeArticleUrlForDedup,
  computeAuthorArticleFacets,
  computeCompositeAuthorId,
  computeDeterministicAuthorId,
  deduplicateAndMergeArticles,
  disambiguateAuthorIdentityWithJev,
  enqueueAuthorEnrichJob,
  extractArticleOwnDomain,
  fetchFreePodcastEpisodesForAuthor,
  handleAuthorAvatarServe,
  healAuthorRegistryRecord,
  lookupAuthorRegistry,
  mergePaginationLedgers,
  mirrorAuthorAvatarToR2,
  normalizeArchivePageUrl,
  normalizeAuthorContentKind,
  normalizeAuthorKeyName,
  normalizeRegistryArticle,
  normalizeRegistryDomain,
  parseAuthorContentKindFilter,
  processAuthorEnrichQueueBatch,
  enqueueAuthorDeadlineContinuation,
  continuationLedgerFingerprint,
  authorResolveEnvironmentForQueueTrigger,
  resolvePublicAvatarUrl,
  saveAuthorRegistryRecord,
  scheduleDjangoAuthorSync,
  type AuthorContentKind,
  type AuthorContentKindFilter,
  type AuthorEnrichQueueMessage,
  type AuthorEnrichmentLayer,
  type AuthorEnrichmentStatus,
  type AuthorRegistryEnv,
  type RegistryAuthorArticle,
  type AuthorRegistryRecord,
  type AuthorSourceFeedReference,
} from "./author-registry";
import {
  corroboratePublisherArchive,
  extractEmployerClaims,
  resolvePublisherCandidates,
  type CrossPlatformEvidenceEdge,
} from "./author-crossplatform";
import { walkPublisherDeepArchive } from "./author-atlantic-archive";

export {
  DEFAULT_AUTHOR_PAGE_SIZE,
  MAX_AUTHOR_PAGE_SIZE,
  MAX_PERSISTED_AUTHOR_ARTICLES,
  fetchFreePodcastEpisodesForAuthor,
  handleAuthorAvatarServe,
  type AuthorContentKind,
  type AuthorContentKindFilter,
  type AuthorEnrichQueueMessage,
  type AuthorEnrichmentLayer,
  type AuthorEnrichmentStatus,
  type AuthorRegistryRecord,
};

export type AuthorAvatarSource =
  | "json_ld_author_image"
  | "rel_me_github"
  | "rel_me_mastodon"
  | "json_ld_sameas_github"
  | "rel_me_x"
  | "json_ld_sameas_x"
  | "twitter_creator"
  | "github_profile_link"
  | "html_avatar_img"
  | "wikipedia_portrait"
  | "twitter_profile_link"
  | "og_image"
  | "unavatar_domain"
  | "apple_touch_icon"
  | "fxtwitter_profile"
  | "rsshub_feed"
  | "native_rss_feed"
  | "firecrawl_scrape"
  | "firecrawl_search"
  | "multi_author_publication"
  | "none";

export type AvatarLicense =
  | "first_party"
  | "cc0"
  | "public_domain"
  | "cc_by"
  | "cc_by_sa"
  | "platform_profile"
  | "unknown";

export interface PostHogEnv {
  POSTHOG_PROJECT_TOKEN?: string;
  POSTHOG_HOST?: string;
}

export interface AuthorResolveEnv
  extends PostHogEnv,
    RssHubEnv,
    FirecrawlEnv,
    AuthorRegistryEnv {}

export interface ResolvedAuthorArticle {
  title: string;
  url: string;
  published_at?: string | null;
  summary?: string | null;
  cover_image_url?: string | null;
  reading_time_minutes?: number | null;
  source_domain?: string | null;
  source_name?: string | null;
  content_kind?: AuthorContentKind;
  /** Structured first-party archive provenance — see RegistryAuthorArticle.kind_authoritative. */
  kind_authoritative?: boolean;
  audio_url?: string | null;
  author_name?: string | null;
  byline_authors?: string[];
  evidence_url?: string | null;
  evidence_source_url?: string | null;
  google_news_decode_failed?: boolean;
  google_news_decode_reason?: string;
  x_article_verified?: boolean;
  x_article_id?: string;
  x_source_post_id?: string;
  x_discovery_endpoint?: string;
  x_discovery_cursor?: string;
  author_attribution_precision_version?: number;
  author_attribution_evidence_attempted_version?: number;
}

export interface AuthorResolvePayload {
  author_id: string;
  domain: string;
  display_name: string;
  is_personal_site: boolean;
  avatar_url: string | null;
  avatar_source: AuthorAvatarSource;
  avatar_license: AvatarLicense | null;
  avatar_attribution: string | null;
  feed_url: string | null;
  bio: string | null;
  same_as: string[];
  articles: ResolvedAuthorArticle[];
  article_count: number;
  has_more: boolean;
  next_cursor: string | null;
  works_snapshot_hash?: string | null;
  works_reconcile_revision?: number;
  content_kinds: AuthorContentKind[];
  source_domains: string[];
  source: AuthorAvatarSource;
  enrichment_layer: AuthorEnrichmentLayer;
  enrichment_status: AuthorEnrichmentStatus;
  stale_while_revalidate: boolean;
  cached_at: string | null;
  identity_conflict: boolean;
  bibliography_exhausted?: boolean;
  unresolved_direct_article_url?: string | null;
}

export interface AuthorArticlesPagePayload {
  author_id: string;
  articles: ResolvedAuthorArticle[];
  article_count: number;
  returned_count: number;
  cursor: string;
  next_cursor: string | null;
  has_more: boolean;
  works_snapshot_hash?: string | null;
  works_reconcile_revision?: number;
  fetched_new_count: number;
  served_from_cache: boolean;
  content_kinds: AuthorContentKind[];
  source_domains: string[];
  continuation_incomplete?: boolean;
  retry_after_seconds?: number;
}

export interface IncrementalArchiveFetchResult {
  pageUrl: string;
  finalUrl: string;
  articles: ResolvedAuthorArticle[];
  discoveredNextUrls: string[];
  method: "feed" | "html" | "firecrawl" | "wordpress_api" | "ghost_api" | "custom_hook" | "failed" | "substack_archive_api";
  /**
   * HTTP status observed for a failed fetch when known. Drives terminal-vs-transient
   * ledger classification at the merge site: 404/410 are definitive negatives that may be
   * ledgered as fetched (retrying is pointless), while 429/5xx/timeout/unknown must stay
   * retryable and never enter the fetched ledger.
   */
  failureStatus?: number;
}

export type IncrementalArchivePageFetcher = (
  pageUrl: string,
  context: {
    authorId: string;
    authorName: string;
    domain: string;
    isPersonalSite: boolean;
  },
  env?: AuthorResolveEnv
) => Promise<IncrementalArchiveFetchResult>;

interface MastodonProfileRef {
  origin: string;
  username: string;
}

interface ExtractedPageSignals {
  displayName: string | null;
  metaAuthorName: string | null;
  ogSiteName: string | null;
  metaDescription: string | null;
  jsonLdAuthorName: string | null;
  jsonLdAuthorBio: string | null;
  jsonLdAuthorImage: string | null;
  jsonLdAuthorUrl: string | null;
  jsonLdSameAs: string[];
  jsonLdPersonNames: string[];
  jsonLdAuthorNames: string[];
  jsonLdPublisherLogo: string | null;
  jsonLdPublisherName: string | null;
  jsonLdHasOrganizationPublisher: boolean;
  jsonLdGithubUser: string | null;
  jsonLdTwitterHandle: string | null;
  relMeGithubUser: string | null;
  relMeTwitterHandle: string | null;
  relMeMastodon: MastodonProfileRef | null;
  relMeUrls: string[];
  twitterCreatorHandle: string | null;
  twitterSiteHandle: string | null;
  githubProfileLinkUser: string | null;
  twitterProfileLinkHandle: string | null;
  mastodonProfileLink: MastodonProfileRef | null;
  htmlAvatarImgUrl: string | null;
  htmlAvatarImgAlt: string | null;
  ogImageUrl: string | null;
  appleTouchIconUrl: string | null;
  feedUrl: string | null;
  indexPageUrls: string[];
}

const CACHE_TTL_SECONDS = 86_400; // 24 hours aligned with Registry freshness TTL
const PAGE_FETCH_TIMEOUT_MS = 5_000;
const EXTERNAL_CHECK_TIMEOUT_MS = 3_000;
const POSTHOG_CAPTURE_TIMEOUT_MS = 2_500;
const DEFAULT_POSTHOG_HOST = "https://us.i.posthog.com";
const MAX_HTML_CHARS = 650_000;
const MAX_AUTHOR_ARCHIVE_HTML_CHARS = 2_000_000;
const MAX_RESOLVED_ARTICLES = MAX_PERSISTED_AUTHOR_ARTICLES;
const MIN_SUFFICIENT_ARTICLES = DEFAULT_AUTHOR_PAGE_SIZE;
const MIN_COMPLETED_ARTICLES = 3;
const INCOMPLETE_REVALIDATION_NEGATIVE_CACHE_TTL_MS = 6 * 60 * 60 * 1000;
const CONTINUATION_NEGATIVE_CACHE_TTL_MS = 6 * 60 * 60 * 1000;
const CONTINUATION_INCOMPLETE_RETRY_TTL_MS = 10 * 60 * 1000;
const MAX_INCREMENTAL_ARCHIVE_PAGES_PER_CALL = 3;
const USER_AGENT = "ReaderPod/1.0 (+https://getreaderpod.app)";

export function capturePostHogEvent(
  env: PostHogEnv | undefined,
  event: string,
  properties: Record<string, unknown>,
  ctx?: ExecutionContext
): void {
  const token = env?.POSTHOG_PROJECT_TOKEN?.trim();
  if (!token) return;

  const rawHost = (env?.POSTHOG_HOST || DEFAULT_POSTHOG_HOST).trim().replace(/\/+$/, "");
  const endpoint = `${rawHost}/capture/`;
  const distinctId =
    typeof properties.distinct_id === "string" && properties.distinct_id.trim()
      ? properties.distinct_id.trim()
      : typeof properties.domain === "string" && properties.domain.trim()
        ? `domain:${properties.domain.trim()}`
        : "readerpod-edge-worker";

  const task = (async () => {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), POSTHOG_CAPTURE_TIMEOUT_MS);
    try {
      const resp = await fetch(endpoint, {
        method: "POST",
        signal: controller.signal,
        headers: {
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          api_key: token,
          event,
          distinct_id: distinctId,
          properties: {
            $lib: "readerpod-cloudflare-worker",
            ...properties,
          },
          timestamp: new Date().toISOString(),
        }),
      });
      await resp.body?.cancel().catch(() => {});
    } catch {
      // Never let telemetry failures impact edge responses
    } finally {
      clearTimeout(timer);
    }
  })();

  if (ctx) {
    ctx.waitUntil(task);
  }
}

const COMMON_INDEX_PATHS = [
  "/posts",
  "/articles",
  "/essays",
  "/writing",
  "/blog",
  "/archive",
];

const NON_ARTICLE_PATH_SEGMENTS = new Set<string>([
  "about",
  "archive",
  "archives",
  "articles",
  "articles.html",
  "author",
  "authors",
  "bio",
  "blog",
  "book",
  "books",
  "cart",
  "categories",
  "category",
  "checkout",
  "contact",
  "cookies",
  "disclaimer",
  "donate",
  "essays",
  "events",
  "faq",
  "feed",
  "feeds",
  "help",
  "home",
  "ind.html",
  "index",
  "index.html",
  "info",
  "legal",
  "login",
  "logout",
  "media",
  "menu",
  "newsletter",
  "newsletters",
  "pages",
  "podcast",
  "podcasts",
  "posts",
  "press",
  "privacy",
  "privacy-policy",
  "register",
  "rss",
  "rss.html",
  "search",
  "shop",
  "signin",
  "signup",
  "sitemap",
  "speaking",
  "sponsor",
  "sponsors",
  "staysubscribed",
  "store",
  "subscribe",
  "support",
  "tag",
  "tags",
  "terms",
  "terms-of-service",
  "thank-you",
  "thanks",
  "unsubscribe",
  "video",
  "videos",
  "writing",
]);

const NON_ARTICLE_TITLES = new Set<string>([
  "about",
  "about me",
  "archive",
  "articles",
  "back to top",
  "blog",
  "books",
  "buy now",
  "click here",
  "contact",
  "contact me",
  "continue reading",
  "cookie policy",
  "essays",
  "events",
  "faq",
  "follow",
  "home",
  "learn more",
  "log in",
  "login",
  "menu",
  "more",
  "newsletter",
  "next",
  "order now",
  "podcast",
  "posts",
  "previous",
  "privacy",
  "privacy policy",
  "read more",
  "rss",
  "search",
  "shop",
  "sign in",
  "sign up",
  "skip to content",
  "speaking",
  "store",
  "subscribe",
  "terms",
  "terms of service",
  "writing",
]);

const WIKIPEDIA_PERSON_KEYWORDS = [
  "born ",
  "writer",
  "author",
  "journalist",
  "essayist",
  "columnist",
  "blogger",
  "programmer",
  "engineer",
  "scientist",
  "professor",
  "researcher",
  "economist",
  "entrepreneur",
  "founder",
  "philosopher",
  "historian",
  "novelist",
  "poet",
  "critic",
  "editor",
  "podcaster",
  "commentator",
  "thinker",
  "psychologist",
  "investor",
  "designer",
  "developer",
  "physicist",
  "mathematician",
  "biologist",
  "academic",
  "scholar",
  "computer scientist",
];

const DOMAIN_REGEX =
  /^(?!\d+\.\d+\.\d+\.\d+$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/;

// Multi-tenant UGC platform hosts whose root domains host millions of independent user accounts
// (platform architecture boundaries — NEVER add editorial newspapers or magazines here;
// publications are classified dynamically via signal-driven `classifySiteAsMultiAuthor`).
const MULTI_TENANT_UGC_PLATFORM_HOSTS = new Set<string>([
  "podcasts.apple.com",
  "open.spotify.com",
  "youtube.com",
  "youtu.be",
  "github.com",
  "mp.weixin.qq.com",
  "zhihu.com",
  "reddit.com",
  "linkedin.com",
]);

// Apex-only multi-tenant blog/newsletter hosting platforms (subdomains like <author>.substack.com are personal sites).
const MULTI_TENANT_UGC_APEX_HOSTS = new Set<string>([
  "medium.com",
  "substack.com",
  "ghost.io",
  "wordpress.com",
  "blogspot.com",
  "github.io",
  "notion.site",
  "mirror.xyz",
  "paragraph.xyz",
  "beehiiv.com",
]);

const RESERVED_GITHUB_PATHS = new Set<string>([
  "about",
  "account",
  "apps",
  "collections",
  "contact",
  "customer-stories",
  "enterprise",
  "events",
  "explore",
  "features",
  "issues",
  "login",
  "marketplace",
  "new",
  "notifications",
  "orgs",
  "organizations",
  "pricing",
  "pulls",
  "search",
  "security",
  "settings",
  "signup",
  "site",
  "sponsors",
  "team",
  "topics",
  "trending",
]);

const RESERVED_TWITTER_HANDLES = new Set<string>([
  "explore",
  "hashtag",
  "home",
  "i",
  "intent",
  "login",
  "messages",
  "notifications",
  "privacy",
  "search",
  "settings",
  "share",
  "signup",
  "tos",
  "widgets",
]);

const AVATAR_IMG_PATH_REGEX =
  /(?:^|\/)(?:avi|avatar|profile|portrait|headshot|author|me|bio(?:[-_+ ]|%20)?pic)(?:(?:[-_+ ]|%20)[a-z0-9]+)*\.(?:jpg|jpeg|png|webp)(?:[?#].*)?$/i;

const TRACKING_OR_DECORATIVE_IMG_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|\/stat\?|\/track\?|\/blank\.(?:gif|png))/i;

const FAVICON_OR_TINY_ICON_URL_RE =
  /(?:\/(?:favicons?|icons?|sprites?)\/|(?:^|\/)(?:favicon|apple-touch-icon|site-icon|mstile|mask-icon|android-chrome|safari-pinned)(?:[-_.\d@a-z]*)\.[a-z0-9]{2,5}(?:[?#].*)?$|-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:[?#].*)?$|\.(?:ico|svg)(?:[?#].*)?$)/i;

const GENERIC_FALLBACK_COVER_RE =
  /(?:\/(?:logos?|brand-assets?)\/|(?:^|\/)(?:default[-_.]?og|og[-_.]?default|social[-_.]?default|share[-_.]?default|placeholder|wordmark|site[-_.]?logo|brand[-_.]?logo|header[-_.]?logo|footer[-_.]?logo|publisher[-_.]?logo)(?:[-_.\d@a-z]*)\.[a-z0-9]{2,5}(?:[?#].*)?$|(?:^|\/)logo(?:[-_.](?:dark|light|white|black|square|small|large|header|footer|mobile|desktop|rgb|cmyk|color|mono|\d+x\d+|\d+w|@\dx))*\.[a-z0-9]{2,5}(?:[?#].*)?$)/i;

const STRICT_AVATAR_LOGO_RE =
  /(?:\/(?:logos?|brand-assets?)\/|(?:^|[/_.-])(?:logo|wordmark|masthead|brand-mark|default-avatar|placeholder)(?:[/_.-]|$))/i;

const PORTRAIT_CLASS_ID_RE =
  /(?:avatar|headshot|portrait|author[-_]*(?:photo|avatar|img|image|pic|portrait|headshot)|profile[-_]*(?:photo|avatar|img|image|pic|portrait|headshot)|writer[-_]*(?:photo|avatar|img|image|pic|portrait)|contributor[-_]*(?:photo|avatar|img|image|pic|portrait)|bio[-_]*(?:photo|avatar|img|image|pic|portrait)|staff[-_]*(?:photo|avatar|img|image|pic|portrait)|byline[-_]*(?:photo|avatar|img|image|pic))/i;

const NON_PORTRAIT_CLASS_ID_RE =
  /(?:^|[\s_-])(?:logo|wordmark|site-brand|navbar-brand|header-logo|footer-logo|favicon|masthead|article-card|post-thumbnail|story-image|hero-image|featured-image|card-image)(?:$|[\s_-])/i;

const COVER_BACKFILL_MAX_PROBES = 8;
const COVER_BACKFILL_TIMEOUT_MS = 2_500;
const COVER_BACKFILL_MAX_BYTES = 32_768;
const COVER_BACKFILL_CONCURRENCY = 4;
const FAST_PROFILE_PROBE_TIMEOUT_MS = 2_500;

export function isLikelyLogoOrIconImageUrl(url: string, strictAvatar = false): boolean {
  const trimmed = (url || "").trim();
  if (!trimmed) return true;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return true;
  } catch {
    return true;
  }
  const full = parsed.toString();
  const pathname = parsed.pathname;
  if (TRACKING_OR_DECORATIVE_IMG_RE.test(full) || FAVICON_OR_TINY_ICON_URL_RE.test(full)) {
    return true;
  }
  if (GENERIC_FALLBACK_COVER_RE.test(pathname)) return true;
  if (strictAvatar && STRICT_AVATAR_LOGO_RE.test(pathname)) return true;
  return false;
}

export function isUsableArticleCoverUrl(url: string | null | undefined): boolean {
  if (!url) return false;
  return !isLikelyLogoOrIconImageUrl(url, false);
}

function extractImageDimensions(
  url: string,
  widthAttr?: string,
  heightAttr?: string
): { width: number; height: number } | null {
  const wAttr = Number.parseInt(widthAttr || "", 10);
  const hAttr = Number.parseInt(heightAttr || "", 10);
  if (Number.isFinite(wAttr) && wAttr > 0 && Number.isFinite(hAttr) && hAttr > 0) {
    return { width: wAttr, height: hAttr };
  }
  const dimMatch = /[-_](\d{2,4})x(\d{2,4})(?:\.[a-z0-9]+)?(?:[?#].*)?$/i.exec(url);
  if (dimMatch) {
    const w = Number.parseInt(dimMatch[1], 10);
    const h = Number.parseInt(dimMatch[2], 10);
    if (w > 0 && h > 0) return { width: w, height: h };
  }
  return null;
}

function pickBestSrcFromSrcset(rawSrcset: string | undefined, baseUrl: string): string | null {
  if (!rawSrcset) return null;
  let bestUrl: string | null = null;
  let bestWidth = -1;
  for (const part of rawSrcset.split(",")) {
    const tokens = part.trim().split(/\s+/).filter(Boolean);
    if (tokens.length === 0) continue;
    const candidate = resolveAbsoluteHttpUrl(tokens[0], baseUrl);
    if (!candidate) continue;
    const widthMatch = /^(\d+)w$/i.exec(tokens[1] || "");
    const width = widthMatch ? Number.parseInt(widthMatch[1], 10) : 0;
    if (!bestUrl || (width > bestWidth && width <= 1200)) {
      bestUrl = candidate;
      bestWidth = width;
    }
  }
  return bestUrl;
}

function extractHumanNameTokens(rawName?: string | null): string[] {
  if (!rawName) return [];
  return rawName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9\u4e00-\u9fff\s]+/g, " ")
    .split(/\s+/)
    .filter((t) => t.length >= 3);
}

/**
 * Signal-driven HTML author portrait extraction.
 * Matches `<img>` tags whose filename/URL matches author name tokens (e.g. `Klarreich_Erica1-520x520.jpg`),
 * explicit avatar/portrait/headshot paths or classes, or author-matching `alt` text — while strictly
 * rejecting publication logos, icons, SVGs, tracking pixels, and article card thumbnails.
 */
export function extractAuthorPortraitImgFromHtml(
  html: string,
  baseUrl: string,
  authorNameHint?: string | null,
  excludedUrls: ReadonlyArray<string | null | undefined> = []
): { url: string; alt: string | null } | null {
  const excludedSet = new Set(
    excludedUrls
      .filter((u): u is string => Boolean(u && u.trim()))
      .map((u) => u.trim().toLowerCase())
  );

  const nameHintLower = (authorNameHint || "").trim().toLowerCase();
  const nameTokens = extractHumanNameTokens(authorNameHint);

  let best: { url: string; alt: string | null; score: number } | null = null;
  const imgRegex = /<img\b[^>]*>/gi;
  let imgMatch: RegExpExecArray | null;

  while ((imgMatch = imgRegex.exec(html)) !== null) {
    const attrs = parseHtmlAttributes(imgMatch[0]);
    const rawCandidates = [
      attrs.src,
      attrs["data-src"],
      attrs["data-lazy-src"],
      attrs["data-original"],
      attrs["data-image"],
    ];

    let absUrl: string | null = null;
    for (const raw of rawCandidates) {
      const resolved = resolveAbsoluteHttpUrl(raw, baseUrl);
      if (resolved) {
        absUrl = resolved;
        break;
      }
    }
    if (!absUrl) {
      absUrl =
        pickBestSrcFromSrcset(attrs.srcset, baseUrl) ||
        pickBestSrcFromSrcset(attrs["data-srcset"], baseUrl);
    }
    if (!absUrl) continue;

    const absLower = absUrl.toLowerCase();
    if (excludedSet.has(absLower)) continue;
    if (isLikelyLogoOrIconImageUrl(absUrl, true)) continue;

    const classAndId = `${attrs.class || ""} ${attrs.id || ""}`;
    if (NON_PORTRAIT_CLASS_ID_RE.test(classAndId)) continue;

    const altRaw = (attrs.alt || "").trim();
    const altLower = altRaw.toLowerCase();
    if (/\b(?:logo|wordmark|favicon|icon|banner|advertisement|sponsor)\b/i.test(altLower)) {
      continue;
    }

    const dims = extractImageDimensions(absUrl, attrs.width, attrs.height);
    if (dims) {
      if (dims.width <= 32 || dims.height <= 32) continue;
      const aspect = Math.max(dims.width / dims.height, dims.height / dims.width);
      if (aspect > 2.2) continue;
    }
    const isSquareOrPortrait = Boolean(
      dims &&
        Math.min(dims.width, dims.height) >= 80 &&
        dims.width / dims.height >= 0.65 &&
        dims.width / dims.height <= 1.45
    );

    let urlSearchableLower = "";
    let basenameLower = "";
    try {
      const parsedImg = new URL(absUrl);
      const decodedPath = decodeURIComponent(parsedImg.pathname).toLowerCase();
      const nestedUrlParam = parsedImg.searchParams.get("url") || parsedImg.searchParams.get("src") || "";
      const decodedNested = nestedUrlParam ? decodeURIComponent(nestedUrlParam).toLowerCase() : "";
      urlSearchableLower = decodedNested ? `${decodedPath} ${decodedNested}` : decodedPath;
      const effectivePath = decodedNested || decodedPath;
      basenameLower = effectivePath.split("/").pop() || effectivePath;
    } catch {
      urlSearchableLower = absLower;
      basenameLower = absLower.split("/").pop() || absLower;
    }

    let score = 0;

    // 1. Filename / URL path matches author name tokens (e.g. `Klarreich_Erica1-520x520.jpg`)
    if (nameTokens.length >= 2) {
      const firstToken = nameTokens[0];
      const lastToken = nameTokens[nameTokens.length - 1];
      const allOrFirstLastInUrl =
        nameTokens.every((tok) => urlSearchableLower.includes(tok)) ||
        (urlSearchableLower.includes(firstToken) && urlSearchableLower.includes(lastToken));
      const surnameInFile = lastToken.length >= 4 && basenameLower.includes(lastToken);
      if (allOrFirstLastInUrl) {
        score += 100;
      } else if (
        surnameInFile &&
        (isSquareOrPortrait ||
          /(?:author|writer|contributor|staff|people|profile|portrait|headshot|bio)/i.test(
            urlSearchableLower
          ))
      ) {
        score += 70;
      }
    }

    // 2. Explicit avatar/portrait/headshot filename convention (`avatar.jpg`, `Bio+pic+casual+crop.jpg`)
    if (AVATAR_IMG_PATH_REGEX.test(absUrl)) {
      score += 85;
    }

    // 3. Semantic portrait/author-photo class or id
    if (PORTRAIT_CLASS_ID_RE.test(classAndId)) {
      score += 80;
    }

    // 4. Alt text matching author name (excluding article titles like "Quantum Leap by Jane Doe")
    if (nameHintLower.length >= 4 && altLower.length >= 4 && altLower.length <= 80) {
      const isExactOrPortraitAlt =
        altLower === nameHintLower ||
        altLower.includes(`photo of ${nameHintLower}`) ||
        altLower.includes(`portrait of ${nameHintLower}`) ||
        altLower.includes(`headshot of ${nameHintLower}`) ||
        altLower === `${nameHintLower} portrait` ||
        altLower === `${nameHintLower} photo` ||
        altLower === `${nameHintLower} headshot`;
      const isTokenMatchAlt =
        nameTokens.length >= 2 &&
        !/\bby\b/i.test(altLower) &&
        nameTokens.every((tok) => altLower.includes(tok));

      if (isExactOrPortraitAlt) {
        score += 90;
      } else if (isTokenMatchAlt) {
        score += 75;
      }
    }

    if (score === 0) continue;

    // Penalize editorial illustration / book-cover filenames when competing against a portrait
    if (/(?:book[-_]?cover|banner|illustration|diagram|screenshot|infographic)/i.test(basenameLower)) {
      score -= 45;
    }

    if (isSquareOrPortrait) {
      score += 15;
    }

    if (score >= 65 && (!best || score > best.score)) {
      best = {
        url: absUrl,
        alt: altRaw.length >= 2 && altRaw.length <= 60 ? altRaw : null,
        score,
      };
    }
  }

  return best ? { url: best.url, alt: best.alt } : null;
}

function isBoilerplateAuthorMetaDescription(text: string | null | undefined, authorName?: string | null): boolean {
  if (!text) return true;
  const cleaned = text.trim();
  if (cleaned.length < 20) return true;
  if (
    /^(?:all\s+)?(?:articles|stories|posts|essays|columns|latest(?:\s+\w+)?|archive|author\s+archive|read\s+(?:the\s+)?latest)\s+(?:written\s+)?(?:by|for|from)\b/i.test(
      cleaned
    )
  ) {
    return true;
  }
  if (authorName) {
    const normAuthor = authorName.trim().toLowerCase();
    const normDesc = cleaned.toLowerCase();
    if (normDesc === normAuthor || normDesc.startsWith(`${normAuthor} |`) || normDesc.startsWith(`${normAuthor} -`)) {
      return true;
    }
  }
  return false;
}

/**
 * Signal-driven extraction of an author's biography from an author profile HTML page
 * when JSON-LD `Person.description` and non-boilerplate `<meta name="description">` are absent.
 * Works across both semantic HTML and CSS-in-JS / Tailwind pages with hashed class names.
 */
export function extractProfileBioFromHtml(html: string, authorName?: string | null): string | null {
  const withoutChrome = html
    .replace(/<script\b[^>]*>[\s\S]*?<\/script\b[^>]*>/gi, " ")
    .replace(/<style\b[^>]*>[\s\S]*?<\/style\b[^>]*>/gi, " ")
    .replace(/<nav\b[^>]*>[\s\S]*?<\/nav\b[^>]*>/gi, " ")
    .replace(/<footer\b[^>]*>[\s\S]*?<\/footer\b[^>]*>/gi, " ");

  // 1. Semantic bio container (`itemprop="description"` or generic author-bio class/id)
  const bioContainerRe =
    /<(?:div|p|section)\b[^>]*(?:itemprop\s*=\s*["']description["']|(?:class|id)\s*=\s*["'][^"']*\b(?:author[-_]?(?:bio|description|desc|about|intro)|bio[-_]?(?:text|content|body|description)|writer[-_]?(?:bio|description)|contributor[-_]?(?:bio|description)|profile[-_]?(?:bio|description|about))\b[^"']*["'])[^>]*>([\s\S]{25,1800}?)<\/(?:div|p|section)>/gi;
  let match: RegExpExecArray | null;
  while ((match = bioContainerRe.exec(withoutChrome)) !== null) {
    const cleaned = cleanBioText(match[1]);
    if (cleaned && cleaned.length >= 25 && !isBoilerplateAuthorMetaDescription(cleaned, authorName)) {
      return cleaned;
    }
  }

  // 2. Class-agnostic lead bio paragraph starting with "<Author Name> is/was/writes/covers/has/,"
  const cleanName = (authorName || "").trim();
  if (cleanName.length >= 4 && cleanName.includes(" ")) {
    const escapedName = cleanName.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const leadBioRe = new RegExp(
      `^${escapedName}(?:\\s+(?:is|was|writes|covers|has|holds|received|earned|works|teaches|serves|edits|reports)\\b|,\\s+)`,
      "i"
    );
    const pRegex = /<p\b[^>]*>([\s\S]{30,1200}?)<\/p>/gi;
    let scanned = 0;
    while ((match = pRegex.exec(withoutChrome)) !== null && scanned < 25) {
      scanned += 1;
      const cleaned = cleanBioText(match[1]);
      if (cleaned && cleaned.length >= 35 && leadBioRe.test(cleaned)) {
        return cleaned;
      }
    }
  }

  return null;
}

export function extractCoverFromHtmlHead(
  headHtml: string,
  pageUrl: string
): { coverImageUrl: string | null; publishedAt: string | null } {
  let ogImage: string | null = null;
  let twitterImage: string | null = null;
  let publishedAt: string | null = null;

  const metaRegex = /<meta\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = metaRegex.exec(headHtml)) !== null) {
    const attrs = parseHtmlAttributes(match[0]);
    const key = (attrs.property || attrs.name || "").toLowerCase();
    const content = attrs.content || "";
    if (!key || !content) continue;

    if ((key === "og:image:secure_url" || key === "og:image") && !ogImage) {
      const resolved = resolveAbsoluteHttpUrl(content, pageUrl);
      if (resolved && isUsableArticleCoverUrl(resolved)) {
        ogImage = resolved;
      }
    } else if ((key === "twitter:image" || key === "twitter:image:src") && !twitterImage) {
      const resolved = resolveAbsoluteHttpUrl(content, pageUrl);
      if (resolved && isUsableArticleCoverUrl(resolved)) {
        twitterImage = resolved;
      }
    } else if (
      (key === "article:published_time" || key === "og:published_time" || key === "pubdate" || key === "date") &&
      !publishedAt
    ) {
      const parsedTs = Date.parse(content.trim());
      if (Number.isFinite(parsedTs)) {
        publishedAt = new Date(parsedTs).toISOString();
      }
    }
  }

  return {
    coverImageUrl: ogImage ?? twitterImage,
    publishedAt,
  };
}

async function readBoundedHtmlHead(resp: Response, maxBytes: number): Promise<string> {
  const body = resp.body;
  if (!body || typeof body.getReader !== "function") {
    const text = await resp.text();
    return text.slice(0, maxBytes);
  }
  const reader = body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: false });
  let html = "";
  let totalBytes = 0;
  try {
    while (totalBytes < maxBytes) {
      const { done, value } = await reader.read();
      if (done || !value) break;
      const remaining = maxBytes - totalBytes;
      const slice = value.byteLength > remaining ? value.subarray(0, remaining) : value;
      totalBytes += slice.byteLength;
      html += decoder.decode(slice, { stream: true });
      if (/<\/head>/i.test(html)) break;
    }
    html += decoder.decode();
  } finally {
    await reader.cancel().catch(() => {});
  }
  return html;
}

async function probeArticleHeadCover(
  articleUrl: string,
  options: { timeoutMs: number; maxBytes: number }
): Promise<{ coverImageUrl: string | null; publishedAt: string | null }> {
  try {
    const parsed = new URL(articleUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      return { coverImageUrl: null, publishedAt: null };
    }
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "x.com" || host === "twitter.com" || host === "news.google.com") {
      return { coverImageUrl: null, publishedAt: null };
    }
  } catch {
    return { coverImageUrl: null, publishedAt: null };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs);
  try {
    const resp = await fetch(articleUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { coverImageUrl: null, publishedAt: null };
    }
    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    if (
      contentType &&
      !contentType.includes("text/html") &&
      !contentType.includes("application/xhtml")
    ) {
      await resp.body?.cancel().catch(() => {});
      return { coverImageUrl: null, publishedAt: null };
    }
    const headHtml = await readBoundedHtmlHead(resp, options.maxBytes);
    return extractCoverFromHtmlHead(headHtml, resp.url || articleUrl);
  } catch {
    return { coverImageUrl: null, publishedAt: null };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Bounded, fail-safe cover thumbnail backfill for articles still missing `cover_image_url`.
 * Fetches ONLY the initial `<head>` HTML chunk (<= 32KB, aborting stream cleanly on `</head>`),
 * extracts `og:image` / `twitter:image` (rejecting favicons, logos, SVGs, and tracking pixels),
 * and opportunistically fills missing `published_at` from `<head>` meta tags.
 */
export async function backfillMissingArticleCovers(
  articles: ResolvedAuthorArticle[],
  options: {
    maxProbes?: number;
    timeoutMs?: number;
    maxBytes?: number;
    concurrency?: number;
  } = {}
): Promise<ResolvedAuthorArticle[]> {
  const maxProbes = Math.max(0, options.maxProbes ?? COVER_BACKFILL_MAX_PROBES);
  const timeoutMs = options.timeoutMs ?? COVER_BACKFILL_TIMEOUT_MS;
  const maxBytes = options.maxBytes ?? COVER_BACKFILL_MAX_BYTES;
  const concurrency = Math.max(1, Math.min(6, options.concurrency ?? COVER_BACKFILL_CONCURRENCY));

  if (maxProbes === 0 || articles.length === 0) return articles;

  const targetIndices: number[] = [];
  for (let i = 0; i < articles.length && targetIndices.length < maxProbes; i += 1) {
    if (!articles[i].cover_image_url) {
      targetIndices.push(i);
    }
  }
  if (targetIndices.length === 0) return articles;

  const result = articles.map((a) => ({ ...a }));
  let cursor = 0;

  const worker = async () => {
    while (cursor < targetIndices.length) {
      const idx = targetIndices[cursor];
      cursor += 1;
      const art = result[idx];
      const probed = await probeArticleHeadCover(art.url, { timeoutMs, maxBytes });
      if (probed.coverImageUrl) {
        art.cover_image_url = probed.coverImageUrl;
      }
      if (!art.published_at && probed.publishedAt) {
        art.published_at = probed.publishedAt;
      }
    }
  };

  await Promise.all(
    Array.from({ length: Math.min(concurrency, targetIndices.length) }, () => worker())
  );

  return result;
}

const MULTI_AUTHOR_PROFILE_PATH_RE =
  /\/(?:profile|profiles|author|authors|writer|writers|contributor|contributors|columnist|columnists|staff|people|journalist|journalists|by)\/[^/?#]+/i;

const DOMAIN_PARKING_RE =
  /\b(domain\s+is\s+for\s+sale|buy\s+this\s+domain|sedo\.com|hugedomains|afternic|dan\.com|godaddy\s+auctions|parked\s+free)\b/i;

// ============================================================================
// Core Utility & Signal Extraction Helpers
// ============================================================================

function normalizeDomain(domainParam?: string | null, urlParam?: string | null): string | null {
  let candidate = (domainParam ?? "").trim().toLowerCase();

  if (!candidate && urlParam) {
    const raw = urlParam.trim();
    try {
      const parsed = new URL(
        raw.startsWith("http://") || raw.startsWith("https://") ? raw : `https://${raw}`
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
    candidate === "localhost" ||
    candidate.endsWith(".local") ||
    candidate.endsWith(".internal") ||
    !DOMAIN_REGEX.test(candidate)
  ) {
    return null;
  }
  return candidate;
}

function isMultiTenantUgcHost(domain: string): boolean {
  if (MULTI_TENANT_UGC_APEX_HOSTS.has(domain)) return true;
  if (MULTI_TENANT_UGC_PLATFORM_HOSTS.has(domain)) return true;
  for (const host of MULTI_TENANT_UGC_PLATFORM_HOSTS) {
    if (domain.endsWith(`.${host}`)) return true;
  }
  return false;
}

function normalizeSafeArticleUrl(rawUrl: string | null, domain: string): string | null {
  if (!rawUrl) return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return null;
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== domain && !host.endsWith(`.${domain}`)) return null;
    return parsed.toString();
  } catch {
    return null;
  }
}

function decodeHtmlEntities(input: string): string {
  return input
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&nbsp;/gi, " ")
    .replace(/&ndash;/gi, "\u2013")
    .replace(/&mdash;/gi, "\u2014")
    .replace(/&lsquo;/gi, "\u2018")
    .replace(/&rsquo;/gi, "\u2019")
    .replace(/&ldquo;/gi, "\u201C")
    .replace(/&rdquo;/gi, "\u201D")
    .replace(/&hellip;/gi, "\u2026")
    .replace(/&ne;/gi, "\u2260")
    .replace(/&#(\d+);/g, (_m, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&#x([0-9a-f]+);/gi, (_m, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : "";
    })
    .replace(/&amp;/gi, "&");
}

function resolveAbsoluteHttpUrl(raw: string | null | undefined, baseUrl: string): string | null {
  if (!raw) return null;
  const cleaned = decodeHtmlEntities(raw).trim();
  if (!cleaned || /^(?:data|javascript|vbscript):/i.test(cleaned)) {
    return null;
  }
  try {
    const resolved = new URL(cleaned, baseUrl);
    if (resolved.protocol !== "https:" && resolved.protocol !== "http:") return null;
    return resolved.toString();
  } catch {
    return null;
  }
}

function parseHtmlAttributes(tag: string): Record<string, string> {
  const attrs: Record<string, string> = {};
  const attrRegex =
    /([a-zA-Z_:][-a-zA-Z0-9_:.]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  const firstSpace = tag.search(/\s/);
  if (firstSpace < 0) return attrs;
  const body = tag.slice(firstSpace);
  let match: RegExpExecArray | null;
  while ((match = attrRegex.exec(body)) !== null) {
    const key = match[1].toLowerCase();
    const val = match[2] ?? match[3] ?? match[4] ?? "";
    attrs[key] = decodeHtmlEntities(val).trim();
  }
  return attrs;
}

function extractGithubUsername(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "github.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1) return null;
    const user = segments[0];
    if (RESERVED_GITHUB_PATHS.has(user.toLowerCase())) return null;
    if (!/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(user)) return null;
    return user;
  } catch {
    return null;
  }
}

function normalizeTwitterHandle(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const handle = raw.trim().replace(/^@+/, "");
  if (!handle) return null;
  if (RESERVED_TWITTER_HANDLES.has(handle.toLowerCase())) return null;
  if (!/^[a-zA-Z0-9_]{1,15}$/.test(handle)) return null;
  return handle;
}

function extractTwitterHandleFromUrl(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1) return null;
    return normalizeTwitterHandle(segments[0]);
  } catch {
    return null;
  }
}

function extractMastodonProfileFromUrl(rawUrl: string): MastodonProfileRef | null {
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "https:") return null;
    const host = parsed.hostname.toLowerCase();
    if (!DOMAIN_REGEX.test(host)) return null;
    if (
      host === "medium.com" ||
      host.endsWith(".medium.com") ||
      host === "youtube.com" ||
      host === "www.youtube.com" ||
      host === "tiktok.com" ||
      host === "www.tiktok.com" ||
      host === "threads.net" ||
      host === "www.threads.net" ||
      host === "threads.com" ||
      host === "www.threads.com" ||
      host === "instagram.com" ||
      host === "www.instagram.com" ||
      host === "x.com" ||
      host === "twitter.com" ||
      host === "github.com" ||
      host === "linkedin.com" ||
      host === "www.linkedin.com" ||
      host === "bsky.app" ||
      host === "facebook.com" ||
      host === "www.facebook.com" ||
      host === "reddit.com" ||
      host === "www.reddit.com" ||
      host === "substack.com"
    ) {
      return null;
    }
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length !== 1 || !segments[0].startsWith("@")) return null;
    const username = segments[0].slice(1);
    if (!/^[a-zA-Z0-9_.-]{1,64}$/.test(username)) return null;
    return { origin: parsed.origin, username };
  } catch {
    return null;
  }
}

function extractImageUrlFromJsonLdField(value: unknown, baseUrl: string): string | null {
  if (!value) return null;
  if (typeof value === "string") return resolveAbsoluteHttpUrl(value, baseUrl);
  if (Array.isArray(value)) {
    for (const item of value) {
      const found = extractImageUrlFromJsonLdField(item, baseUrl);
      if (found) return found;
    }
    return null;
  }
  if (typeof value === "object") {
    const obj = value as Record<string, unknown>;
    for (const key of ["url", "contentUrl", "@id"]) {
      const candidate = obj[key];
      if (typeof candidate === "string") {
        const resolved = resolveAbsoluteHttpUrl(candidate, baseUrl);
        if (resolved) return resolved;
      }
    }
  }
  return null;
}

function collectSameAsUrls(value: unknown): string[] {
  if (!value) return [];
  if (typeof value === "string") return [value];
  if (Array.isArray(value)) {
    return value.filter((item): item is string => typeof item === "string");
  }
  return [];
}

function matchesSchemaType(rawType: unknown, target: string): boolean {
  const lower = target.toLowerCase();
  if (typeof rawType === "string") {
    const cleaned = rawType.toLowerCase().replace(/^https?:\/\/schema\.org\//, "");
    return cleaned === lower;
  }
  if (Array.isArray(rawType)) {
    return rawType.some((t) => matchesSchemaType(t, target));
  }
  return false;
}

function isPersonType(rawType: unknown): boolean {
  return matchesSchemaType(rawType, "person");
}

function isProfilePageType(rawType: unknown): boolean {
  return matchesSchemaType(rawType, "profilepage");
}

function isOrganizationType(rawType: unknown): boolean {
  return (
    matchesSchemaType(rawType, "organization") ||
    matchesSchemaType(rawType, "newsmediaorganization") ||
    matchesSchemaType(rawType, "publisher")
  );
}

function cleanBioText(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const cleaned = decodeHtmlEntities(raw.replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
  if (cleaned.length < 4) return null;
  return cleaned.length > 500 ? `${cleaned.slice(0, 497).trimEnd()}...` : cleaned;
}

function stripTagsAndClean(rawHtml: string): string {
  return decodeHtmlEntities(rawHtml.replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}

function cleanPageTitle(rawTitle: string): string | null {
  const collapsed = decodeHtmlEntities(rawTitle).replace(/\s+/g, " ").trim();
  if (!collapsed) return null;
  const parts = collapsed.split(/\s+[|\u2014\u2013-]\s+/);
  const first = parts[0]?.trim() || collapsed;
  return first.slice(0, 80);
}

function extractMetaContentByNames(html: string, wantedNames: ReadonlySet<string>): string | null {
  const uncommentedHtml = html.replace(/<!--[\s\S]*?-->/g, " ");
  const metaRegex = /<meta\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = metaRegex.exec(uncommentedHtml)) !== null) {
    const attrs = parseHtmlAttributes(match[0]);
    const name = (attrs.name || attrs.property || "").toLowerCase();
    if (!wantedNames.has(name) || !attrs.content) continue;
    return decodeHtmlEntities(attrs.content).replace(/\s+/g, " ").trim() || null;
  }
  return null;
}

function extractArticleTitleFromHtmlDocument(html: string): string | null {
  const metaTitle = extractMetaContentByNames(
    html,
    new Set(["og:title", "twitter:title", "parsely-title", "sailthru.title"])
  );
  if (metaTitle) return cleanPageTitle(metaTitle);
  const titleMatch = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(html.replace(/<!--[\s\S]*?-->/g, " "));
  return titleMatch ? cleanPageTitle(titleMatch[1]) : null;
}

function extractJsonLdSignals(html: string, baseUrl: string) {
  let authorName: string | null = null;
  let authorBio: string | null = null;
  let authorImage: string | null = null;
  let authorUrl: string | null = null;
  let publisherLogoUrl: string | null = null;
  let publisherName: string | null = null;
  let hasOrganizationPublisher = false;
  let githubUser: string | null = null;
  let twitterHandle: string | null = null;

  const sameAsSet = new Set<string>();
  const personNameSet = new Set<string>();
  const authorNameSet = new Set<string>();
  const jsonLdNodesById = new Map<string, Record<string, unknown>>();

  const registerJsonLdId = (rawId: unknown, node: Record<string, unknown>) => {
    if (typeof rawId !== "string" || !rawId.trim()) return;
    const id = rawId.trim();
    jsonLdNodesById.set(id, node);
    const resolved = resolveAbsoluteHttpUrl(id, baseUrl);
    if (resolved) jsonLdNodesById.set(resolved, node);
  };

  const collectJsonLdIds = (node: unknown, depth: number) => {
    if (!node || depth > 6) return;
    if (Array.isArray(node)) {
      for (const item of node) collectJsonLdIds(item, depth + 1);
      return;
    }
    if (typeof node !== "object") return;
    const obj = node as Record<string, unknown>;
    registerJsonLdId(obj["@id"], obj);
    for (const value of Object.values(obj)) collectJsonLdIds(value, depth + 1);
  };

  const resolveJsonLdReference = (node: Record<string, unknown>): Record<string, unknown> | null => {
    const rawId = node["@id"];
    if (typeof rawId !== "string" || !rawId.trim()) return null;
    const id = rawId.trim();
    const direct = jsonLdNodesById.get(id);
    if (direct) return direct;
    const resolved = resolveAbsoluteHttpUrl(id, baseUrl);
    return resolved ? jsonLdNodesById.get(resolved) || null : null;
  };

  const recordPersonName = (rawName: string, asAuthor = false) => {
    const trimmed = rawName.trim();
    if (!trimmed) return;
    if (!authorName) authorName = trimmed;
    personNameSet.add(trimmed);
    if (asAuthor) authorNameSet.add(trimmed);
  };

  const recordSameAsUrl = (rawUrl: string) => {
    const resolved = resolveAbsoluteHttpUrl(rawUrl, baseUrl);
    if (!resolved) return;
    sameAsSet.add(resolved);
    if (!githubUser) {
      const gh = extractGithubUsername(resolved);
      if (gh) githubUser = gh;
    }
    if (!twitterHandle) {
      const tw = extractTwitterHandleFromUrl(resolved);
      if (tw) twitterHandle = tw;
    }
  };

  const inspectPerson = (node: Record<string, unknown>, asAuthor = false) => {
    if (typeof node.name === "string" && node.name.trim()) {
      recordPersonName(node.name, asAuthor);
    }
    if (!authorBio) {
      const desc =
        (typeof node.description === "string" && cleanBioText(node.description)) ||
        (typeof node.jobTitle === "string" && cleanBioText(node.jobTitle)) ||
        null;
      if (desc) authorBio = desc;
    }
    if (!authorImage) {
      const img = extractImageUrlFromJsonLdField(node.image, baseUrl);
      if (img) authorImage = img;
    }
    if (!authorUrl && typeof node.url === "string") {
      const resolvedUrl = resolveAbsoluteHttpUrl(node.url, baseUrl);
      if (resolvedUrl) {
        authorUrl = resolvedUrl;
        sameAsSet.add(resolvedUrl);
      }
    }
    for (const sameAs of collectSameAsUrls(node.sameAs)) {
      recordSameAsUrl(sameAs);
    }
  };

  const inspectNode = (node: unknown, depth: number) => {
    if (!node || depth > 6) return;
    if (Array.isArray(node)) {
      for (const item of node) inspectNode(item, depth + 1);
      return;
    }
    if (typeof node !== "object") return;
    const obj = node as Record<string, unknown>;

    if (isProfilePageType(obj["@type"])) {
      if (obj.mainEntity && typeof obj.mainEntity === "object") {
        inspectPerson(obj.mainEntity as Record<string, unknown>);
      }
      if (obj.about && typeof obj.about === "object") {
        inspectPerson(obj.about as Record<string, unknown>);
      }
      for (const sameAs of collectSameAsUrls(obj.sameAs)) {
        recordSameAsUrl(sameAs);
      }
    }

    if (isPersonType(obj["@type"])) {
      inspectPerson(obj);
    }

    if (isOrganizationType(obj["@type"])) {
      hasOrganizationPublisher = true;
      if (!publisherName && typeof obj.name === "string" && obj.name.trim()) {
        publisherName = obj.name.trim().slice(0, 100);
      }
      if (!publisherLogoUrl) {
        const logo = extractImageUrlFromJsonLdField(obj.logo, baseUrl);
        if (logo) publisherLogoUrl = logo;
      }
    }

    if (obj.publisher && typeof obj.publisher === "object") {
      const pub = obj.publisher as Record<string, unknown>;
      if (isOrganizationType(pub["@type"]) || typeof pub.name === "string") {
        if (isOrganizationType(pub["@type"])) hasOrganizationPublisher = true;
        if (!publisherName && typeof pub.name === "string" && pub.name.trim()) {
          publisherName = pub.name.trim().slice(0, 100);
        }
      }
      if (!publisherLogoUrl) {
        const logo = extractImageUrlFromJsonLdField(pub.logo, baseUrl);
        if (logo) publisherLogoUrl = logo;
      }
    }

    if (obj.author) {
      const authors = Array.isArray(obj.author) ? obj.author : [obj.author];
      for (const a of authors) {
        if (typeof a === "string" && a.trim()) {
          recordPersonName(a, true);
        } else if (a && typeof a === "object") {
          const authorObj = a as Record<string, unknown>;
          if (!isOrganizationType(authorObj["@type"])) {
            const referenced = resolveJsonLdReference(authorObj);
            if (referenced && referenced !== authorObj && !isOrganizationType(referenced["@type"])) {
              inspectPerson(referenced, true);
            }
            inspectPerson(authorObj, true);
          }
        }
      }
    }

    if (obj.creator && typeof obj.creator === "object") {
      const creatorObj = obj.creator as Record<string, unknown>;
      if (!isOrganizationType(creatorObj["@type"])) {
        inspectPerson(creatorObj, true);
      }
    }

    if (obj.mainEntity) inspectNode(obj.mainEntity, depth + 1);
    if (obj["@graph"]) inspectNode(obj["@graph"], depth + 1);
  };

  const scriptRegex =
    /<script\b[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi;
  const parsedDocuments: unknown[] = [];
  let match: RegExpExecArray | null;
  while ((match = scriptRegex.exec(html)) !== null) {
    const rawJson = match[1].trim();
    if (!rawJson) continue;
    try {
      parsedDocuments.push(JSON.parse(rawJson) as unknown);
    } catch {
      // Ignore malformed JSON-LD blocks
    }
  }
  // JSON-LD references are document-global in practice: an Article may point to a Person
  // `@id` declared in a later graph node or script. Collect all ids before interpretation.
  for (const parsed of parsedDocuments) collectJsonLdIds(parsed, 0);
  for (const parsed of parsedDocuments) inspectNode(parsed, 0);

  return {
    authorName,
    authorBio,
    authorImage,
    authorUrl,
    sameAs: Array.from(sameAsSet),
    personNames: Array.from(personNameSet),
    authorNames: Array.from(authorNameSet),
    publisherLogoUrl,
    publisherName,
    hasOrganizationPublisher,
    githubUser,
    twitterHandle,
  };
}

export function extractTargetPersonIdentityLinksFromHtml(
  html: string,
  baseUrl: string,
  targetName: string
): { sameAs: string[]; authorUrl: string | null } {
  const normalizedTarget = normalizeAuthorKeyName(targetName.normalize("NFC"));
  if (!normalizedTarget) return { sameAs: [], authorUrl: null };

  const sameAsSet = new Set<string>();
  let authorUrl: string | null = null;

  const recordTargetPerson = (value: unknown, requirePersonType: boolean) => {
    if (!value || typeof value !== "object" || Array.isArray(value)) return;
    const node = value as Record<string, unknown>;
    if (requirePersonType && !isPersonType(node["@type"])) return;
    if (isOrganizationType(node["@type"]) && !isPersonType(node["@type"])) return;
    if (typeof node.name !== "string" || normalizeAuthorKeyName(node.name.normalize("NFC")) !== normalizedTarget) return;

    if (!authorUrl && typeof node.url === "string") {
      const resolvedUrl = resolveAbsoluteHttpUrl(node.url, baseUrl);
      if (resolvedUrl) {
        authorUrl = resolvedUrl;
        sameAsSet.add(resolvedUrl);
      }
    }
    for (const sameAs of collectSameAsUrls(node.sameAs)) {
      const resolved = resolveAbsoluteHttpUrl(sameAs, baseUrl);
      if (resolved) sameAsSet.add(resolved);
    }
  };

  const inspectNode = (node: unknown, depth: number) => {
    if (!node || depth > 6) return;
    if (Array.isArray(node)) {
      for (const item of node) inspectNode(item, depth + 1);
      return;
    }
    if (typeof node !== "object") return;
    const obj = node as Record<string, unknown>;

    recordTargetPerson(obj, true);

    if (isProfilePageType(obj["@type"])) {
      recordTargetPerson(obj.mainEntity, false);
      recordTargetPerson(obj.about, false);
    }

    if (obj.author) {
      const authors = Array.isArray(obj.author) ? obj.author : [obj.author];
      for (const author of authors) recordTargetPerson(author, false);
    }
    recordTargetPerson(obj.creator, false);

    if (obj.mainEntity) inspectNode(obj.mainEntity, depth + 1);
    if (obj["@graph"]) inspectNode(obj["@graph"], depth + 1);
  };

  const scriptRegex =
    /<script\b[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi;
  let match: RegExpExecArray | null;
  while ((match = scriptRegex.exec(html)) !== null) {
    const rawJson = match[1].trim();
    if (!rawJson) continue;
    try {
      inspectNode(JSON.parse(rawJson), 0);
    } catch {
      // Ignore malformed JSON-LD blocks
    }
  }

  return { sameAs: Array.from(sameAsSet), authorUrl };
}

function extractSignalsFromHtml(
  html: string,
  baseUrl: string,
  authorNameHint?: string | null
): ExtractedPageSignals {
  const jsonLd = extractJsonLdSignals(html, baseUrl);
  const uncommentedHtml = html.replace(/<!--[\s\S]*?-->/g, " ");

  let metaAuthor: string | null = null;
  let metaDescription: string | null = null;
  let ogSiteName: string | null = null;
  let ogImageUrl: string | null = null;
  let twitterImageUrl: string | null = null;
  let twitterCreatorHandle: string | null = null;
  let twitterSiteHandle: string | null = null;
  let relMeGithubUser: string | null = null;
  let relMeTwitterHandle: string | null = null;
  let relMeMastodon: MastodonProfileRef | null = null;
  const relMeUrlSet = new Set<string>();
  let githubProfileLinkUser: string | null = null;
  let twitterProfileLinkHandle: string | null = null;
  let mastodonProfileLink: MastodonProfileRef | null = null;
  let htmlAvatarImgUrl: string | null = null;
  let htmlAvatarImgAlt: string | null = null;
  let appleTouchIconUrl: string | null = null;
  let feedUrl: string | null = null;
  const indexPageUrls: string[] = [];
  const seenIndexUrls = new Set<string>();

  const baseHost = (() => {
    try {
      return new URL(baseUrl).hostname.toLowerCase().replace(/^www\./, "");
    } catch {
      return "";
    }
  })();

  const metaRegex = /<meta\b[^>]*>/gi;
  let metaMatch: RegExpExecArray | null;
  while ((metaMatch = metaRegex.exec(uncommentedHtml)) !== null) {
    const attrs = parseHtmlAttributes(metaMatch[0]);
    const name = (attrs.name || attrs.property || "").toLowerCase();
    const content = attrs.content || "";
    if (!name || !content) continue;

    if ((name === "author" || name === "parsely-author" || name === "sailthru.author") && !metaAuthor) {
      metaAuthor = content.slice(0, 80);
    } else if ((name === "description" || name === "og:description") && !metaDescription) {
      metaDescription = cleanBioText(content);
    } else if (name === "og:site_name" && !ogSiteName) {
      ogSiteName = content.slice(0, 80);
    } else if (name === "og:image" && !ogImageUrl) {
      ogImageUrl = resolveAbsoluteHttpUrl(content, baseUrl);
    } else if ((name === "twitter:image" || name === "twitter:image:src") && !twitterImageUrl) {
      twitterImageUrl = resolveAbsoluteHttpUrl(content, baseUrl);
    } else if (name === "twitter:creator" && !twitterCreatorHandle) {
      twitterCreatorHandle = normalizeTwitterHandle(content);
    } else if (name === "twitter:site" && !twitterSiteHandle) {
      twitterSiteHandle = normalizeTwitterHandle(content);
    }
  }

  const linkRegex = /<link\b[^>]*>/gi;
  let linkMatch: RegExpExecArray | null;
  while ((linkMatch = linkRegex.exec(uncommentedHtml)) !== null) {
    const attrs = parseHtmlAttributes(linkMatch[0]);
    const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
    const href = attrs.href;
    if (!href) continue;

    if (relTokens.includes("me")) {
      const abs = resolveAbsoluteHttpUrl(href, baseUrl);
      if (abs) {
        relMeUrlSet.add(abs);
        if (!relMeGithubUser) {
          const gh = extractGithubUsername(abs);
          if (gh) relMeGithubUser = gh;
        }
        if (!relMeTwitterHandle) {
          const tw = extractTwitterHandleFromUrl(abs);
          if (tw) relMeTwitterHandle = tw;
        }
        if (!relMeMastodon) {
          const masto = extractMastodonProfileFromUrl(abs);
          if (masto) relMeMastodon = masto;
        }
      }
    }

    if (!feedUrl && relTokens.includes("alternate")) {
      const type = (attrs.type || "").toLowerCase().split(";")[0].trim();
      if (
        type === "application/rss+xml" ||
        type === "application/atom+xml" ||
        type === "application/feed+json"
      ) {
        feedUrl = resolveAbsoluteHttpUrl(href, baseUrl);
      }
    }

    if (
      !appleTouchIconUrl &&
      (relTokens.includes("apple-touch-icon") || relTokens.includes("apple-touch-icon-precomposed"))
    ) {
      appleTouchIconUrl = resolveAbsoluteHttpUrl(href, baseUrl);
    }
  }

  const anchorRegex = /<(?:a|area)\b[^>]*>/gi;
  let anchorMatch: RegExpExecArray | null;
  while ((anchorMatch = anchorRegex.exec(uncommentedHtml)) !== null) {
    const tag = anchorMatch[0];
    const hasRelMe = /\brel\s*=\s*["'][^"']*\bme\b/i.test(tag);
    const hasGithub = /github\.com\//i.test(tag);
    const hasTwitter = /(?:twitter\.com|x\.com)\//i.test(tag);
    const hasMastodonHint = /\/@[a-zA-Z0-9_.-]{1,64}(?:\/|["'?#\s>]|$)/i.test(tag);
    const hasIndexHint =
      /href\s*=\s*["'](?:[^"']*\/)?(?:posts|articles|essays|writing|blog|archive|notes|dispatches|columns|articles\.html)(?:\/|["'?#])/i.test(
        tag
      );
    if (!hasRelMe && !hasGithub && !hasTwitter && !hasMastodonHint && !hasIndexHint) continue;

    const attrs = parseHtmlAttributes(tag);
    if (!attrs.href) continue;
    const abs = resolveAbsoluteHttpUrl(attrs.href, baseUrl);
    if (!abs) continue;

    if (hasRelMe) {
      const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
      if (relTokens.includes("me")) {
        relMeUrlSet.add(abs);
        if (!relMeGithubUser) {
          const gh = extractGithubUsername(abs);
          if (gh) relMeGithubUser = gh;
        }
        if (!relMeTwitterHandle) {
          const tw = extractTwitterHandleFromUrl(abs);
          if (tw) relMeTwitterHandle = tw;
        }
        if (!relMeMastodon) {
          const masto = extractMastodonProfileFromUrl(abs);
          if (masto) relMeMastodon = masto;
        }
      }
    }

    if (hasGithub && !githubProfileLinkUser) {
      const gh = extractGithubUsername(abs);
      if (gh) githubProfileLinkUser = gh;
    }

    if (hasTwitter && !twitterProfileLinkHandle) {
      const tw = extractTwitterHandleFromUrl(abs);
      if (tw) twitterProfileLinkHandle = tw;
    }

    if (hasMastodonHint && !mastodonProfileLink) {
      const masto = extractMastodonProfileFromUrl(abs);
      if (masto) mastodonProfileLink = masto;
    }

    if (hasIndexHint && baseHost) {
      try {
        const parsed = new URL(abs);
        const linkHost = parsed.hostname.toLowerCase().replace(/^www\./, "");
        if (linkHost === baseHost) {
          parsed.hash = "";
          const cleanUrl = parsed.toString();
          if (!seenIndexUrls.has(cleanUrl)) {
            seenIndexUrls.add(cleanUrl);
            indexPageUrls.push(cleanUrl);
          }
        }
      } catch {
        // Ignore invalid URL
      }
    }
  }

  const portraitMatch = extractAuthorPortraitImgFromHtml(
    uncommentedHtml,
    baseUrl,
    authorNameHint || jsonLd.authorName || ogSiteName || null,
    [jsonLd.publisherLogoUrl, appleTouchIconUrl]
  );
  if (portraitMatch) {
    htmlAvatarImgUrl = portraitMatch.url;
    htmlAvatarImgAlt = portraitMatch.alt;
  }

  const titleMatch = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(uncommentedHtml);
  const title = titleMatch ? cleanPageTitle(titleMatch[1]) : null;
  const displayName = jsonLd.authorName || metaAuthor || ogSiteName || title || null;

  return {
    displayName,
    metaAuthorName: metaAuthor,
    ogSiteName,
    metaDescription,
    jsonLdAuthorName: jsonLd.authorName,
    jsonLdAuthorBio: jsonLd.authorBio,
    jsonLdAuthorImage: jsonLd.authorImage,
    jsonLdAuthorUrl: jsonLd.authorUrl,
    jsonLdSameAs: jsonLd.sameAs,
    jsonLdPersonNames: jsonLd.personNames,
    jsonLdAuthorNames: jsonLd.authorNames,
    jsonLdPublisherLogo: jsonLd.publisherLogoUrl,
    jsonLdPublisherName: jsonLd.publisherName,
    jsonLdHasOrganizationPublisher: jsonLd.hasOrganizationPublisher,
    jsonLdGithubUser: jsonLd.githubUser,
    jsonLdTwitterHandle: jsonLd.twitterHandle,
    relMeGithubUser,
    relMeTwitterHandle,
    relMeMastodon,
    relMeUrls: Array.from(relMeUrlSet),
    twitterCreatorHandle,
    twitterSiteHandle,
    githubProfileLinkUser,
    twitterProfileLinkHandle,
    mastodonProfileLink,
    htmlAvatarImgUrl,
    htmlAvatarImgAlt,
    ogImageUrl: ogImageUrl ?? twitterImageUrl,
    appleTouchIconUrl,
    feedUrl,
    indexPageUrls,
  };
}

function emptySignals(): ExtractedPageSignals {
  return {
    displayName: null,
    metaAuthorName: null,
    ogSiteName: null,
    metaDescription: null,
    jsonLdAuthorName: null,
    jsonLdAuthorBio: null,
    jsonLdAuthorImage: null,
    jsonLdAuthorUrl: null,
    jsonLdSameAs: [],
    jsonLdPersonNames: [],
    jsonLdAuthorNames: [],
    jsonLdPublisherLogo: null,
    jsonLdPublisherName: null,
    jsonLdHasOrganizationPublisher: false,
    jsonLdGithubUser: null,
    jsonLdTwitterHandle: null,
    relMeGithubUser: null,
    relMeTwitterHandle: null,
    relMeMastodon: null,
    relMeUrls: [],
    twitterCreatorHandle: null,
    twitterSiteHandle: null,
    githubProfileLinkUser: null,
    twitterProfileLinkHandle: null,
    mastodonProfileLink: null,
    htmlAvatarImgUrl: null,
    htmlAvatarImgAlt: null,
    ogImageUrl: null,
    appleTouchIconUrl: null,
    feedUrl: null,
    indexPageUrls: [],
  };
}

function mergeSignals(
  primary: ExtractedPageSignals,
  secondary: ExtractedPageSignals
): ExtractedPageSignals {
  return {
    displayName: primary.displayName ?? secondary.displayName,
    metaAuthorName: primary.metaAuthorName ?? secondary.metaAuthorName,
    ogSiteName: primary.ogSiteName ?? secondary.ogSiteName,
    metaDescription: primary.metaDescription ?? secondary.metaDescription,
    jsonLdAuthorName: primary.jsonLdAuthorName ?? secondary.jsonLdAuthorName,
    jsonLdAuthorBio: primary.jsonLdAuthorBio ?? secondary.jsonLdAuthorBio,
    jsonLdAuthorImage: primary.jsonLdAuthorImage ?? secondary.jsonLdAuthorImage,
    jsonLdAuthorUrl: primary.jsonLdAuthorUrl ?? secondary.jsonLdAuthorUrl,
    jsonLdSameAs: Array.from(new Set([...primary.jsonLdSameAs, ...secondary.jsonLdSameAs])),
    jsonLdPersonNames: Array.from(
      new Set([...primary.jsonLdPersonNames, ...secondary.jsonLdPersonNames])
    ),
    jsonLdAuthorNames: Array.from(
      new Set([...primary.jsonLdAuthorNames, ...secondary.jsonLdAuthorNames])
    ),
    jsonLdPublisherLogo: primary.jsonLdPublisherLogo ?? secondary.jsonLdPublisherLogo,
    jsonLdPublisherName: primary.jsonLdPublisherName ?? secondary.jsonLdPublisherName,
    jsonLdHasOrganizationPublisher:
      primary.jsonLdHasOrganizationPublisher || secondary.jsonLdHasOrganizationPublisher,
    jsonLdGithubUser: primary.jsonLdGithubUser ?? secondary.jsonLdGithubUser,
    jsonLdTwitterHandle: primary.jsonLdTwitterHandle ?? secondary.jsonLdTwitterHandle,
    relMeGithubUser: primary.relMeGithubUser ?? secondary.relMeGithubUser,
    relMeTwitterHandle: primary.relMeTwitterHandle ?? secondary.relMeTwitterHandle,
    relMeMastodon: primary.relMeMastodon ?? secondary.relMeMastodon,
    relMeUrls: Array.from(new Set([...primary.relMeUrls, ...secondary.relMeUrls])),
    twitterCreatorHandle: primary.twitterCreatorHandle ?? secondary.twitterCreatorHandle,
    twitterSiteHandle: primary.twitterSiteHandle ?? secondary.twitterSiteHandle,
    githubProfileLinkUser: primary.githubProfileLinkUser ?? secondary.githubProfileLinkUser,
    twitterProfileLinkHandle: primary.twitterProfileLinkHandle ?? secondary.twitterProfileLinkHandle,
    mastodonProfileLink: primary.mastodonProfileLink ?? secondary.mastodonProfileLink,
    htmlAvatarImgUrl: primary.htmlAvatarImgUrl ?? secondary.htmlAvatarImgUrl,
    htmlAvatarImgAlt: primary.htmlAvatarImgAlt ?? secondary.htmlAvatarImgAlt,
    ogImageUrl: primary.ogImageUrl ?? secondary.ogImageUrl,
    appleTouchIconUrl: primary.appleTouchIconUrl ?? secondary.appleTouchIconUrl,
    feedUrl: primary.feedUrl ?? secondary.feedUrl,
    indexPageUrls: Array.from(new Set([...primary.indexPageUrls, ...secondary.indexPageUrls])),
  };
}

async function fetchHtmlWithTimeout(
  targetUrl: string,
  timeoutMs: number = PAGE_FETCH_TIMEOUT_MS,
  maxChars: number = MAX_HTML_CHARS
): Promise<{ html: string; finalUrl: string } | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    let currentUrl = targetUrl;
    for (let hop = 0; hop < 4; hop += 1) {
      const validated = validateSafePublicHttpUrl(currentUrl);
      if (!validated.ok) return null;
      currentUrl = validated.url.toString();
      if (isOriginThrottleOpen(currentUrl)) return null;
      const resp = await withOriginConcurrency(currentUrl, () => fetch(currentUrl, {
        method: "GET",
        redirect: "manual",
        signal: controller.signal,
        headers: {
          "User-Agent": USER_AGENT,
          Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
        },
      }));
      if (resp.status >= 300 && resp.status < 400) {
        const location = resp.headers.get("location");
        await resp.body?.cancel().catch(() => {});
        if (!location) return null;
        const redirected = validateSafePublicHttpUrl(location, currentUrl);
        if (!redirected.ok) return null;
        currentUrl = redirected.url.toString();
        continue;
      }
      if (!resp.ok) {
        noteOriginHttpResult(currentUrl, resp.status, resp.headers.get("retry-after"));
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      noteOriginHttpResult(currentUrl, resp.status);
      const contentType = (resp.headers.get("content-type") || "").toLowerCase();
      if (
        contentType &&
        !contentType.includes("text/html") &&
        !contentType.includes("application/xhtml")
      ) {
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      const text = await resp.text();
      return {
        html: text.slice(0, maxChars),
        finalUrl: currentUrl,
      };
    }
    return null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function probeStandardCmsAuthorProfilePage(
  domain: string,
  authorName: string,
  timeoutMs: number = FAST_PROFILE_PROBE_TIMEOUT_MS
): Promise<{ html: string; finalUrl: string } | null> {
  const cleanDomain = domain.trim().toLowerCase().replace(/^www\./, "").replace(/\/+$/, "");
  if (!cleanDomain || isMultiTenantUgcHost(cleanDomain) || isXHost(cleanDomain)) return null;
  const slug = buildAuthorSlug(authorName);
  if (!slug || !slug.includes("-")) return null;

  const candidates = [
    `https://${cleanDomain}/authors/${slug}/`,
    `https://${cleanDomain}/author/${slug}/`,
    `https://${cleanDomain}/users/${slug}/`,
  ];
  if (cleanDomain.split(".").length <= 3) {
    candidates.push(
      `https://www.${cleanDomain}/authors/${slug}/`,
      `https://www.${cleanDomain}/author/${slug}/`,
      `https://www.${cleanDomain}/users/${slug}/`
    );
  }

  const nameTokens = extractHumanNameTokens(authorName);
  const pages = await Promise.all(
    Array.from(new Set(candidates)).map((url) => fetchHtmlWithTimeout(url, timeoutMs, MAX_AUTHOR_ARCHIVE_HTML_CHARS))
  );

  for (const page of pages) {
    if (!page || !page.html) continue;
    if (!isAuthorScopedFeedUrl(page.finalUrl, authorName)) continue;
    const titleMatch = /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(page.html);
    const h1Match = /<h1\b[^>]*>([\s\S]*?)<\/h1>/i.exec(page.html);
    const headingText = stripTagsAndClean(`${titleMatch?.[1] || ""} ${h1Match?.[1] || ""}`).toLowerCase();
    if (
      nameTokens.length > 0 &&
      !nameTokens.every((tok) => headingText.includes(tok))
    ) {
      continue;
    }
    return page;
  }

  return null;
}

async function fetchHomepageWithFallback(
  domain: string
): Promise<{ html: string; finalUrl: string } | null> {
  const apex = await fetchHtmlWithTimeout(`https://${domain}/`);
  if (apex) return apex;
  return fetchHtmlWithTimeout(`https://www.${domain}/`);
}

async function resolveMastodonAvatar(
  profile: MastodonProfileRef
): Promise<{ avatarUrl: string; displayName: string | null } | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXTERNAL_CHECK_TIMEOUT_MS);
  try {
    const lookupUrl = `${profile.origin}/api/v1/accounts/lookup?acct=${encodeURIComponent(profile.username)}`;
    const resp = await fetch(lookupUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/json",
      },
    });
    if (!resp.ok) return null;
    const data = (await resp.json()) as {
      avatar?: string;
      avatar_static?: string;
      display_name?: string;
    };
    const avatarRaw = data.avatar_static || data.avatar;
    const avatarUrl = resolveAbsoluteHttpUrl(avatarRaw, profile.origin);
    if (!avatarUrl || avatarUrl.includes("/avatars/original/missing.png")) return null;
    return { avatarUrl, displayName: (data.display_name || "").trim() || null };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function headCheckImageUrl(imageUrl: string, timeoutMs: number): Promise<boolean> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const resp = await fetch(imageUrl, {
      method: "HEAD",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "image/*,*/*;q=0.8",
      },
    });
    if (resp.ok) {
      const contentType = (resp.headers.get("content-type") || "").toLowerCase();
      return contentType.startsWith("image/");
    }
    if (resp.status === 405) {
      const getResp = await fetch(imageUrl, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: {
          "User-Agent": USER_AGENT,
          Accept: "image/*,*/*;q=0.8",
        },
      });
      const contentType = (getResp.headers.get("content-type") || "").toLowerCase();
      await getResp.body?.cancel().catch(() => {});
      return getResp.ok && contentType.startsWith("image/");
    }
    return false;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
}

function extractDateFromUrlOrContext(url: string, surrounding: string): string | null {
  const urlDateMatch = /\/(20\d{2})\/(0[1-9]|1[0-2])(?:\/(0[1-9]|[12]\d|3[01]))?\//.exec(url);
  if (urlDateMatch) {
    const [, year, month, day] = urlDateMatch;
    return `${year}-${month}-${day || "01"}T00:00:00Z`;
  }
  const timeTagMatch = /<time\b[^>]*datetime\s*=\s*["']([^"']+)["']/i.exec(surrounding);
  if (timeTagMatch?.[1]) {
    const parsed = Date.parse(timeTagMatch[1]);
    if (Number.isFinite(parsed)) return new Date(parsed).toISOString();
  }
  return null;
}

const ANCHOR_CONTROL_OR_METADATA_TITLE_RE =
  /^(?:save|saved|share|bookmark|read\s+more|listen|watch|subscribe|sign\s+in|log\s+in|essay|essays|article|articles|video|videos|podcast|podcasts|audio|news|opinion|analysis|review|reviews|column|columns|story|stories)$/i;

function normalizeAnchorTitleCandidate(raw: string): string | null {
  const cleaned = stripTagsAndClean(raw).replace(/\s+/g, " ").trim();
  if (cleaned.length < 8 || cleaned.length > 160) return null;
  const lower = cleaned.toLowerCase();
  if (NON_ARTICLE_TITLES.has(lower) || ANCHOR_CONTROL_OR_METADATA_TITLE_RE.test(cleaned)) {
    return null;
  }
  if (!/[a-z0-9\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]/i.test(cleaned)) return null;
  if (!cleaned.includes(" ") && cleaned.length < 14) return null;
  return cleaned;
}

function anchorTitleScore(text: string, tagWeight: number): number {
  const length = text.length;
  const wordCount = text.split(/\s+/).filter(Boolean).length;
  let score = tagWeight;
  if (length >= 18 && length <= 90) score += 30;
  else if (length >= 91 && length <= 130) score += 14;
  else score += 6;
  if (wordCount >= 3 && wordCount <= 14) score += 14;
  if (/^(?:essay|article|video|podcast|audio|news)\s+/i.test(text)) score -= 55;
  if (/^(?:by|written\s+by)\s+/i.test(text)) score -= 70;
  return score;
}

/**
 * Extracts the editorial headline inside complex article-card anchors without
 * concatenating metadata, summaries, bylines, image captions, or save controls.
 * Falls back to the legacy whole-anchor text only for simple anchors.
 */
const GENERIC_WORK_LINK_LABEL_RE =
  /^(?:(?:view|read|open|download)\s+)?(?:full\s+)?(?:article|paper|essay|publication|pdf)(?:\s+here)?$/i;
const DECORATIVE_ICON_LABEL_RE = /(?:\b(?:black|white|color|colour)\s+)?(?:twitter|x|facebook|linkedin|instagram|github|social)?\s*icon$/i;

function extractNearestPrecedingHeadingTitle(html: string, anchorIndex: number): string | null {
  const windowStart = Math.max(0, anchorIndex - 4_000);
  const preceding = html.slice(windowStart, anchorIndex);
  let best: { text: string; position: number } | null = null;
  const headingRegex = /<h[1-6]\b[^>]*>([\s\S]*?)<\/h[1-6]>/gi;
  let match: RegExpExecArray | null;
  while ((match = headingRegex.exec(preceding)) !== null) {
    const text = normalizeAnchorTitleCandidate(match[1]);
    if (text) best = { text, position: match.index };
  }
  return best?.text || null;
}

function extractArticleTitleFromAnchor(innerHtml: string, attrs: Record<string, string>): string {
  const candidates: Array<{ text: string; score: number; position: number }> = [];
  for (const tag of ["h1", "h2", "h3", "h4", "h5", "h6", "p", "span", "div"]) {
    const elementRegex = new RegExp(`<${tag}\\b[^>]*>([\\s\\S]*?)<\\/${tag}>`, "gi");
    let match: RegExpExecArray | null;
    while ((match = elementRegex.exec(innerHtml)) !== null) {
      const text = normalizeAnchorTitleCandidate(match[1]);
      if (!text) continue;
      const tagWeight = tag.startsWith("h") ? 110 : tag === "p" ? 76 : tag === "span" ? 38 : 24;
      candidates.push({ text, score: anchorTitleScore(text, tagWeight), position: match.index });
    }
  }

  for (const rawAttr of [attrs["aria-label"], attrs.title]) {
    const text = normalizeAnchorTitleCandidate(
      (rawAttr || "").replace(/^(?:read|open|view)\s+(?:article\s+)?/i, "").replace(/^permalink\s+to\s+/i, "")
    );
    if (text) {
      candidates.push({ text, score: anchorTitleScore(text, 96), position: -1 });
    }
  }

  if (candidates.length > 0) {
    candidates.sort((a, b) => b.score - a.score || a.position - b.position);
    return candidates[0].text;
  }
  return stripTagsAndClean(innerHtml);
}

function normalizedExactPersonName(value: string | null | undefined): string {
  return normalizeAuthorKeyName((value || "").normalize("NFC"));
}

function structuredPersonNameForTarget(value: string | null | undefined, targetName: string): string | null {
  const normalizedTarget = normalizedExactPersonName(targetName);
  if (!normalizedTarget) return null;
  const clean = (value || "").trim().replace(/\s+/g, " ");
  if (!clean) return null;
  if (normalizedExactPersonName(clean) === normalizedTarget) return clean;
  const firstSegment = clean.split(",")[0]?.trim() || "";
  if (firstSegment && firstSegment !== clean && normalizedExactPersonName(firstSegment) === normalizedTarget) {
    return firstSegment;
  }
  return null;
}

function structuredAuthorNameForTarget(names: readonly string[], targetName: string): string | null {
  for (const name of names) {
    const match = structuredPersonNameForTarget(name, targetName);
    if (match) return match;
  }
  return null;
}

function canonicalArticleMatchKey(rawUrl: string): string {
  return (canonicalizeArticleUrlForDedup(rawUrl) || rawUrl).toLowerCase().replace(/\/+$/, "");
}

function xSourcePostIdFromArticleUrl(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const match = /^\/[^/]+\/(?:status|article)\/(\d{10,25})(?:\/|$)/.exec(parsed.pathname);
    return match?.[1] || null;
  } catch {
    return null;
  }
}

function directArticleUrlMatchesPersistedWork(article: ResolvedAuthorArticle, directUrl: string): boolean {
  const directKey = canonicalArticleMatchKey(directUrl);
  if (!directKey) return false;
  const candidateUrls = [article.url, article.evidence_url, article.evidence_source_url]
    .filter((url): url is string => typeof url === "string" && Boolean(url.trim()));
  if (candidateUrls.some((url) => canonicalArticleMatchKey(url) === directKey)) return true;
  const directPostId = xSourcePostIdFromArticleUrl(directUrl);
  return Boolean(
    directPostId &&
      candidateUrls.some((url) => xSourcePostIdFromArticleUrl(url) === directPostId)
  );
}

function publicUnresolvedDirectArticleUrl(rawUrl: string): string | null {
  // Unresolved author state is public, so private share tokens and tracking parameters are
  // stripped, but content-selecting query parameters must survive or revalidation retries
  // would target a generic endpoint rather than the requested work.
  return sanitizeArticleUrlForPersistence(rawUrl);
}

function attachArchiveCardAuthorEvidence(
  html: string,
  pageUrl: string,
  articles: ResolvedAuthorArticle[],
  authorName: string | null | undefined
): void {
  const targetName = normalizedExactPersonName(authorName);
  if (!targetName || articles.length === 0) return;

  const { document } = parseHTML(html);
  const anchors = Array.from(document.querySelectorAll("a[href]"));
  if (anchors.length === 0) return;

  // Bounded-ancestor card resolution: modern publishers use hashed utility classes
  // (Vox `_110vy5ii`) that no keyword matcher can know. The card is the nearest ancestor
  // that contains the anchor plus meaningful sibling text but is not the whole document —
  // walk at most 6 levels and prefer semantic containers when present.
  const nearestCard = (anchor: Element): Element | null => {
    const semantic = anchor.closest("article,li,[class*=post],[class*=entry],[class*=card],[class*=story],[class*=article]");
    if (semantic) return semantic;
    // Walk bounded ancestors and return the nearest container that actually CONTAINS the
    // normalized target name — the byline sits in a sibling subtree of the title link, so
    // stopping at the first substance container (title alone satisfies length) misses it.
    // CONTAINMENT INVARIANT: the walk must never escape the single-card subtree into
    // section/page-level containers. Aeon-style profile pages group cards under
    // <section><h2>Edited by <author></h2>…; escaping into that section would convert
    // EDITORIAL role evidence into false AUTHOR evidence for every card in the section.
    // Structural rules, not publisher-specific: (a) never cross section/main/body or any
    // element whose own heading child carries role-negative text (edited/curated/compiled
    // by); (b) hard text cap sized for one card, not a section; (c) depth tightened.
    const target = normalizedExactPersonName(authorName);
    const roleNegativeRe = /(?:edited|curated|compiled|introduced|commissioned)\s+by\b/i;
    let node: Element | null = anchor.parentElement;
    for (let depth = 0; node && depth < 4; depth += 1) {
      const tag = (node.tagName || "").toLowerCase();
      if (tag === "section" || tag === "main" || tag === "body" || tag === "html") return null;
      const text = (node.textContent || "").trim();
      if (text.length > 1500) return null; // past the single card into multi-card containers
      // A container whose own direct heading carries role-negative text naming the target
      // is a section-level editorial grouping, never card-level author evidence.
      const headings = Array.from(node.querySelectorAll(":scope > h1,:scope > h2,:scope > h3,:scope > header h1,:scope > header h2,:scope > header h3"));
      const headingText = headings.map((hh) => hh.textContent || "").join(" ");
      if (roleNegativeRe.test(headingText) && target && normalizedExactPersonName(headingText).includes(target)) return null;
      if (target && normalizedExactPersonName(text).includes(target) && text.length >= 40) return node;
      node = node.parentElement;
    }
    return null;
  };
  const bylineEvidenceFor = (anchor: Element): boolean => {
    const card = nearestCard(anchor);
    if (!card) return false;
    const cardAnchors = Array.from(card.querySelectorAll("a[href]"));
    const hasAuthorLink = cardAnchors.some((candidate) => {
      if (normalizedExactPersonName(candidate.textContent || "") !== targetName) return false;
      const attrs = [
        candidate.getAttribute("rel") || "",
        candidate.getAttribute("class") || "",
        candidate.getAttribute("data-event-element") || "",
        candidate.getAttribute("href") || "",
      ].join(" ").toLowerCase();
      return /(?:^|\b)author(?:\b|$)|byline|writer/.test(attrs);
    });
    if (hasAuthorLink) return true;
    const visibleHtml = (card.innerHTML || "")
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, " ")
      .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, " ")
      .replace(/<[^>]+>/g, " ");
    const normalizedCardText = normalizedExactPersonName(visibleHtml);
    // Role-aware exact evidence: author-profile pages often group cards under headings such
    // as “Written by X” versus “Edited by X”. Both contain the exact target name, but only
    // authorial roles are bibliography evidence. A bare exact-name byline remains positive;
    // explicit non-author roles are negative unless the same compact role phrase also says
    // the target wrote/authored the work (“written and read by X”).
    let sawPositive = false;
    let searchFrom = 0;
    for (;;) {
      const index = normalizedCardText.indexOf(targetName, searchFrom);
      if (index < 0) break;
      const beforeChar = index === 0 ? " " : normalizedCardText[index - 1];
      const afterChar = normalizedCardText[index + targetName.length] || " ";
      if (!/\s/.test(beforeChar) || !/\s/.test(afterChar)) {
        searchFrom = index + targetName.length;
        continue;
      }
      const rolePrefix = normalizedCardText.slice(Math.max(0, index - 80), index);
      const positiveRole = /(?:written|authored|reported|created)(?:\s+and\s+[\p{L}]+){0,2}\s+by\s*$/u.test(rolePrefix);
      const negativeRole = /(?:edited|curated|selected|introduced|translated|adapted|illustrated|photographed|produced|read|narrated|hosted|performed)(?:\s+and\s+[\p{L}]+){0,2}\s+by\s*$/u.test(rolePrefix);
      if (positiveRole || !negativeRole) {
        sawPositive = true;
        break;
      }
      searchFrom = index + targetName.length;
    }
    return sawPositive;
  };

  for (const article of articles) {
    if (article.author_name) continue;
    const articleKey = canonicalArticleMatchKey(article.url);
    for (const anchor of anchors) {
      const href = anchor.getAttribute("href") || "";
      const resolved = resolveAbsoluteHttpUrl(href, pageUrl);
      if (!resolved || canonicalArticleMatchKey(resolved) !== articleKey) continue;
      if (bylineEvidenceFor(anchor)) {
        article.author_name = authorName || null;
        break;
      }
    }
  }
}

function extractArticlesFromHtmlChunk(
  html: string,
  pageUrl: string,
  domain: string,
  sourceName: string | null,
  options?: { isPersonalSite?: boolean; authorName?: string | null }
): ResolvedAuthorArticle[] {
  const results: ResolvedAuthorArticle[] = [];
  const seenUrls = new Set<string>();
  const seenTitles = new Set<string>();

  const normalizedPagePath = (() => {
    try {
      return new URL(pageUrl).pathname.replace(/\/+$/, "").toLowerCase();
    } catch {
      return "";
    }
  })();

  const anchorBlockRegex = /<a\b([^>]*)>([\s\S]*?)<\/a>/gi;
  let match: RegExpExecArray | null;
  while ((match = anchorBlockRegex.exec(html)) !== null) {
    if (results.length >= MAX_RESOLVED_ARTICLES) break;
    const attrs = parseHtmlAttributes(`<a ${match[1]}>`);
    const rawHref = attrs.href;
    if (
      !rawHref ||
      rawHref.startsWith("#") ||
      /^(?:mailto|javascript|data|vbscript):/i.test(rawHref)
    ) {
      continue;
    }

    const absUrl = resolveAbsoluteHttpUrl(rawHref, pageUrl);
    if (!absUrl) continue;

    let parsed: URL;
    try {
      parsed = new URL(absUrl);
    } catch {
      continue;
    }

    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    const personalBibliographyPage =
      options?.isPersonalSite === true &&
      /(?:^|\/)(?:articles?|essays?|writings?|publications?|papers?|works?)(?:\/|$)/i.test(
        normalizedPagePath
      );
    if (host !== domain && !personalBibliographyPage) continue;

    const cleanPath = parsed.pathname.replace(/\/+$/, "");
    if (!cleanPath || cleanPath === "/" || cleanPath.toLowerCase() === normalizedPagePath) {
      continue;
    }
    const decodedCleanPath = (() => {
      try {
        return decodeURIComponent(cleanPath);
      } catch {
        return cleanPath;
      }
    })();
    if (
      /\.(?:jpg|jpeg|png|gif|webp|svg|ico|pdf|docx|doc|pptx|ppt|xlsx|xls|rtf|odt|epub|zip|mp3|mp4|css|js|xml|json)$/i.test(
        decodedCleanPath
      )
    ) {
      continue;
    }

    const segments = cleanPath.split("/").filter(Boolean).map((s) => s.toLowerCase());
    if (segments.length === 0) continue;
    if (segments.length === 1 && NON_ARTICLE_PATH_SEGMENTS.has(segments[0])) continue;
    if (
      segments[0] === "tag" ||
      segments[0] === "tags" ||
      segments[0] === "category" ||
      segments[0] === "categories" ||
      segments[0] === "author" ||
      segments[0] === "authors" ||
      segments[0] === "page"
    ) {
      continue;
    }

    let title = extractArticleTitleFromAnchor(match[2], attrs);
    if (GENERIC_WORK_LINK_LABEL_RE.test(title) || DECORATIVE_ICON_LABEL_RE.test(title)) {
      title = extractNearestPrecedingHeadingTitle(html, match.index) || "";
    }
    if (title.length < 8 || title.length > 160) continue;
    const lowerTitle = title.toLowerCase();
    if (NON_ARTICLE_TITLES.has(lowerTitle)) continue;
    if (!title.includes(" ") && title.length < 14) continue;

    parsed.hash = "";
    const canonicalArticleUrl = parsed.toString();
    const urlKey = canonicalArticleUrl.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(urlKey) || seenTitles.has(lowerTitle)) continue;

    seenUrls.add(urlKey);
    seenTitles.add(lowerTitle);

    const contextStart = Math.max(0, match.index - 200);
    const contextEnd = Math.min(html.length, match.index + match[0].length + 420);
    const itemContext = html.slice(contextStart, contextEnd);
    const publishedAt = extractDateFromUrlOrContext(canonicalArticleUrl, itemContext);
    results.push({
      title,
      url: canonicalArticleUrl,
      published_at: publishedAt,
      summary: null,
      cover_image_url: null,
      reading_time_minutes: null,
      source_domain: extractArticleOwnDomain(canonicalArticleUrl, domain),
      source_name: sourceName,
      content_kind: normalizeAuthorContentKind(null, { url: canonicalArticleUrl, title }),
      audio_url: null,
    });
  }

  return results;
}

const PAGINATION_QUERY_RE = /[?&](?:page|p|paged|offset|cursor|after|start)=[^&#]+/i;
const PAGINATION_PATH_RE = /\/(?:page|p|archive)\/\d+(?:\/|$)/i;
const PAGINATION_LABEL_RE = /^(?:next|next\s+page|older|older\s+posts|older\s+articles|more|load\s+more|page\s+\d+|→|»|›)$/i;

/**
 * Signal-driven discovery of pagination/archive links (`<link rel="next">`, `<a rel="next">`,
 * `?page=2`, `/page/2`, etc.) from any HTML profile or archive page.
 * ZERO hardcoded publisher domains.
 */
export function extractPaginationLinksFromHtml(
  html: string,
  baseUrl: string,
  domain: string
): string[] {
  if (!html || !baseUrl) return [];
  const normalizedBase = normalizeArchivePageUrl(baseUrl);
  const basePaginationMatch = normalizedBase?.match(/^(https?:\/\/[^/]+)(\/.+)\/(?:page|p|archive)\/\d+$/i);
  const normalizedBaseArchiveRoot = basePaginationMatch
    ? normalizeArchivePageUrl(`${basePaginationMatch[1]}${basePaginationMatch[2]}`)
    : null;
  const cleanDomain = domain.trim().toLowerCase().replace(/^www\./, "");
  let basePathPrefix = "";
  try {
    const parsedBase = new URL(baseUrl);
    basePathPrefix = parsedBase.pathname.replace(/\/+$/, "").toLowerCase();
  } catch {
    basePathPrefix = "";
  }

  const found: string[] = [];
  const seen = new Set<string>();
  const recordUrl = (rawHref: string | undefined) => {
    if (!rawHref) return;
    const abs = resolveAbsoluteHttpUrl(rawHref, baseUrl);
    if (!abs) return;
    const canon = normalizeArchivePageUrl(abs);
    if (!canon || canon === normalizedBase || seen.has(canon)) return;
    try {
      const parsed = new URL(canon);
      const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
      if (cleanDomain && host !== cleanDomain && !host.endsWith(`.${cleanDomain}`)) {
        return;
      }
    } catch {
      return;
    }
    seen.add(canon);
    found.push(canon);

    const pathPaginationMatch = canon.match(/^(https?:\/\/[^/]+)(\/.+)\/(?:page|p|archive)\/\d+$/i);
    if (pathPaginationMatch) {
      const archiveRoot = normalizeArchivePageUrl(`${pathPaginationMatch[1]}${pathPaginationMatch[2]}`);
      if (
        archiveRoot &&
        archiveRoot !== normalizedBase &&
        archiveRoot !== normalizedBaseArchiveRoot &&
        archiveRoot !== canon &&
        !seen.has(archiveRoot)
      ) {
        seen.add(archiveRoot);
        found.push(archiveRoot);
      }
    }
  };

  // 1. <link rel="next" href="...">
  const linkRegex = /<link\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = linkRegex.exec(html)) !== null && found.length < 20) {
    const attrs = parseHtmlAttributes(match[0]);
    const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
    if (relTokens.includes("next") && attrs.href) {
      recordUrl(attrs.href);
    }
  }

  // 2. <a ...>...</a> pagination links
  const anchorRegex = /<a\b([^>]*)>([\s\S]*?)<\/a>/gi;
  while ((match = anchorRegex.exec(html)) !== null && found.length < 20) {
    const attrs = parseHtmlAttributes(`<a ${match[1]}>`);
    const rawHref = attrs.href;
    if (
      !rawHref ||
      rawHref.startsWith("#") ||
      rawHref.startsWith("mailto:") ||
      rawHref.startsWith("javascript:")
    ) {
      continue;
    }
    const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
    const ariaLabel = (attrs["aria-label"] || "").trim();
    const innerText = stripTagsAndClean(match[2]);
    const abs = resolveAbsoluteHttpUrl(rawHref, baseUrl);
    if (!abs) continue;

    const isRelNext = relTokens.includes("next");
    const hasPaginationPattern = PAGINATION_QUERY_RE.test(abs) || PAGINATION_PATH_RE.test(abs);
    const hasPaginationLabel =
      PAGINATION_LABEL_RE.test(innerText) || PAGINATION_LABEL_RE.test(ariaLabel);

    if (isRelNext || hasPaginationPattern) {
      recordUrl(abs);
      continue;
    }

    if (hasPaginationLabel) {
      try {
        const parsed = new URL(abs);
        const pathLower = parsed.pathname.replace(/\/+$/, "").toLowerCase();
        if (
          parsed.search.length > 1 ||
          (basePathPrefix && basePathPrefix !== "/" && pathLower.startsWith(basePathPrefix))
        ) {
          recordUrl(abs);
        }
      } catch {
        // ignore invalid URL
      }
    }
  }

  return found;
}

function extractNextFeedUrlsFromFeedDocument(rawText: string, feedUrl: string): string[] {
  const trimmed = rawText.trimStart();
  const normalizedBase = normalizeArchivePageUrl(feedUrl);
  const found: string[] = [];
  const seen = new Set<string>();
  const add = (rawHref: string | undefined) => {
    if (!rawHref) return;
    const abs = resolveAbsoluteHttpUrl(rawHref, feedUrl);
    const canon = normalizeArchivePageUrl(abs);
    if (!canon || canon === normalizedBase || seen.has(canon)) return;
    seen.add(canon);
    found.push(canon);
  };

  if (trimmed.startsWith("{")) {
    try {
      const parsed = JSON.parse(trimmed) as { next_url?: unknown };
      if (typeof parsed.next_url === "string") {
        add(parsed.next_url);
      }
    } catch {
      // ignore invalid JSON
    }
    return found;
  }

  const linkRegex = /<link\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = linkRegex.exec(trimmed)) !== null && found.length < 5) {
    const attrs = parseHtmlAttributes(match[0]);
    const relTokens = (attrs.rel || "").toLowerCase().split(/\s+/).filter(Boolean);
    if (relTokens.includes("next") && attrs.href) {
      add(attrs.href);
    }
  }
  return found;
}

export function extractArticlesFromHtml(
  html: string,
  pageUrl: string,
  domain: string,
  sourceName: string | null,
  options?: { isPersonalSite?: boolean; authorName?: string | null }
): ResolvedAuthorArticle[] {
  // DOM-level non-author-surface exclusion BEFORE any extraction: rail/recirculation/
  // recommendation containers (incl. nested-div rails like Vox `duet--layout--rail`) are
  // sitewide surface even on author archive pages. Regex stripping cannot balance nested
  // divs, so this uses the real DOM. Wrong-author contamination probe: rows 513836/513910/
  // 514003/513613 all live in rail modules on Constance Grady's archive.
  let domCleaned = html;
  try {
    const { document: railDoc } = parseHTML(html);
    const railSelector = "[class*=rail],[class*=related],[class*=recommend],[class*=recirc],[class*=trending],[class*=most-popular],[class*=most_read],[class*=most-read],[class*=more-from],[class*=elsewhere],[id*=related],[id*=rail]";
    for (const el of Array.from(railDoc.querySelectorAll(railSelector))) {
      el.remove();
    }
    domCleaned = railDoc.documentElement.outerHTML;
  } catch {
    // DOM failure must never block extraction — fall back to the raw html.
  }
  const withoutChrome = domCleaned
    .replace(/<header\b[^>]*>[\s\S]*?<\/header>/gi, " ")
    .replace(/<nav\b[^>]*>[\s\S]*?<\/nav>/gi, " ")
    .replace(/<footer\b[^>]*>[\s\S]*?<\/footer>/gi, " ")
    .replace(/<aside\b[^>]*>[\s\S]*?<\/aside>/gi, " ")
    .replace(/<menu\b[^>]*>[\s\S]*?<\/menu>/gi, " ");
  const mainArticles = extractArticlesFromHtmlChunk(withoutChrome, pageUrl, domain, sourceName, options);
  attachArchiveCardAuthorEvidence(html, pageUrl, mainArticles, options?.authorName);
  if (mainArticles.length >= 3) return mainArticles;
  if (options?.isPersonalSite === false) return mainArticles;
  const fallbackArticles = extractArticlesFromHtmlChunk(html, pageUrl, domain, sourceName, options);
  attachArchiveCardAuthorEvidence(html, pageUrl, fallbackArticles, options?.authorName);
  return fallbackArticles;
}

async function fetchJsonWithTimeout(
  targetUrl: string,
  timeoutMs: number = PAGE_FETCH_TIMEOUT_MS,
  statusOut?: { status?: number }
): Promise<{ json: unknown; finalUrl: string; headers: Headers } | null> {
  try {
    let currentUrl = targetUrl;
    for (let hop = 0; hop < 4; hop += 1) {
      const validated = validateSafePublicHttpUrl(currentUrl);
      if (!validated.ok) return null;
      currentUrl = validated.url.toString();
      if (isOriginThrottleOpen(currentUrl)) return null;
      const resp = await withOriginConcurrency(currentUrl, async () => {
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
          return await fetch(currentUrl, {
            method: "GET",
            redirect: "manual",
            signal: controller.signal,
            headers: {
              "User-Agent": USER_AGENT,
              Accept: "application/json;q=0.9,*/*;q=0.1",
            },
          });
        } finally {
          clearTimeout(timer);
        }
      });
      if (resp.status >= 300 && resp.status < 400) {
        const location = resp.headers.get("location");
        await resp.body?.cancel().catch(() => {});
        if (!location) return null;
        const redirected = validateSafePublicHttpUrl(location, currentUrl);
        if (!redirected.ok) return null;
        currentUrl = redirected.url.toString();
        continue;
      }
      if (!resp.ok) {
        if (statusOut) statusOut.status = resp.status;
        noteOriginHttpResult(currentUrl, resp.status, resp.headers.get("retry-after"));
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      if (statusOut) statusOut.status = resp.status;
      noteOriginHttpResult(currentUrl, resp.status);
      const contentType = (resp.headers.get("content-type") || "").toLowerCase();
      if (contentType && !contentType.includes("json")) {
        await resp.body?.cancel().catch(() => {});
        return null;
      }
      return { json: await resp.json(), finalUrl: currentUrl, headers: resp.headers };
    }
    return null;
  } catch {
    return null;
  }
}

type WordPressApiPost = {
  evidencePageUrl?: string;
  id?: unknown;
  date_gmt?: unknown;
  link?: unknown;
  title?: { rendered?: unknown } | string;
  excerpt?: { rendered?: unknown } | string;
  author?: unknown;
};

type WordPressApiUser = {
  id?: unknown;
  name?: unknown;
  slug?: unknown;
  link?: unknown;
};

function wordPressRenderedText(value: { rendered?: unknown } | string | undefined): string {
  if (!value) return "";
  const raw = typeof value === "string" ? value : typeof value.rendered === "string" ? value.rendered : "";
  return stripTagsAndClean(raw);
}

const WORDPRESS_ARCHIVE_PAGE_TIMEOUT_MS = 25_000;

function wordPressPostsEndpoint(origin: string, page: number): string | null {
  try {
    const url = new URL("/wp-json/wp/v2/posts", origin);
    url.searchParams.set("per_page", "100");
    url.searchParams.set("page", String(page));
    url.searchParams.set("_fields", "id,date_gmt,link,title,excerpt,author");
    return url.toString();
  } catch {
    return null;
  }
}

async function fetchWordPressApiAuthorMap(
  origin: string,
  authorIds: ReadonlyArray<number>
): Promise<Map<number, WordPressApiUser>> {
  const users = new Map<number, WordPressApiUser>();
  const ids = authorIds.slice(0, 25);
  // Batch resolution first: one include query is far less timeout/429-prone on slow origins
  // than a serial per-id probe loop, and WordPress core supports it natively.
  try {
    const batchUrl = new URL("/wp-json/wp/v2/users", origin);
    batchUrl.searchParams.set("include", ids.join(","));
    batchUrl.searchParams.set("per_page", "100");
    batchUrl.searchParams.set("_fields", "id,name,slug,link");
    const batch = await fetchJsonWithTimeout(batchUrl.toString(), WORDPRESS_ARCHIVE_PAGE_TIMEOUT_MS);
    if (batch && Array.isArray(batch.json)) {
      for (const user of batch.json as WordPressApiUser[]) {
        const id = Number(user?.id);
        if (Number.isInteger(id) && id > 0) users.set(id, user);
      }
    }
  } catch {
    // Fall through to per-id probing below.
  }
  for (const authorId of ids) {
    if (users.has(authorId)) continue;
    try {
      const url = new URL(`/wp-json/wp/v2/users/${authorId}`, origin);
      url.searchParams.set("_fields", "id,name,slug,link");
      const result = await fetchJsonWithTimeout(url.toString(), FAST_PROFILE_PROBE_TIMEOUT_MS);
      const user = result?.json;
      if (user && typeof user === "object" && !Array.isArray(user)) {
        users.set(authorId, user as WordPressApiUser);
      }
    } catch {
      // A hidden or rate-limited users endpoint means missing evidence, not a negative authorship proof.
    }
  }
  return users;
}

function wordPressApiPostsToArticles(
  posts: WordPressApiPost[],
  usersById: ReadonlyMap<number, WordPressApiUser>,
  canonicalOrigin: string,
  domain: string,
  sourceName: string | null,
  options: { isPersonalSite?: boolean; authorName?: string | null } | undefined,
  defaultEvidenceUrl: string
): ResolvedAuthorArticle[] {
  const targetName = normalizedExactPersonName(options?.authorName);
  const allowOwnerAttribution = options?.isPersonalSite === true && Boolean(targetName);
  const canonicalHost = normalizeRegistryDomain(domain);
  const articles: ResolvedAuthorArticle[] = [];
  const seen = new Set<string>();

  // Mixed-site guard: a personal-site owner can only be attributed posts carrying no author
  // id at all, or the owner's own id. When several distinct writer ids appear, posts with a
  // different unresolved id are missing evidence — never proof of the owner's authorship.
  // The owner id is whichever id resolves to the target name, the only id present, or the
  // dominant majority id on a verified personal site (guest posters are a small minority).
  const authorIdCounts = new Map<number, number>();
  for (const post of posts) {
    const id = Number(post.author);
    if (Number.isInteger(id) && id > 0) authorIdCounts.set(id, (authorIdCounts.get(id) || 0) + 1);
  }
  const distinctAuthorIds = Array.from(authorIdCounts.keys());
  const mixedAuthorship = distinctAuthorIds.length > 1;
  let ownerAuthorId: number | null = null;
  if (allowOwnerAttribution) {
    for (const id of authorIdCounts.keys()) {
      const resolved = normalizedExactPersonName(String(usersById.get(id)?.name || ""));
      if (resolved && resolved === targetName) {
        ownerAuthorId = id;
        break;
      }
    }
    if (ownerAuthorId === null && distinctAuthorIds.length === 1) {
      ownerAuthorId = distinctAuthorIds[0];
    }
    if (ownerAuthorId === null && mixedAuthorship) {
      let majorityId: number | null = null;
      let majorityCount = 0;
      for (const [id, count] of authorIdCounts) {
        if (count > majorityCount) {
          majorityId = id;
          majorityCount = count;
        }
      }
      const totalWithIds = Array.from(authorIdCounts.values()).reduce((sum, count) => sum + count, 0);
      if (majorityId !== null && totalWithIds > 0 && majorityCount / totalWithIds >= 0.8) {
        ownerAuthorId = majorityId;
      }
    }
  }

  for (const post of posts) {
    const rawLink = typeof post.link === "string" ? post.link.trim() : "";
    if (!rawLink) continue;
    const canonical = canonicalizeArticleUrlForDedup(rawLink);
    if (!canonical || seen.has(canonical.toLowerCase())) continue;
    try {
      const postHost = normalizeRegistryDomain(new URL(canonical).hostname);
      if (postHost !== canonicalHost && !postHost.endsWith(`.${canonicalHost}`)) continue;
    } catch {
      continue;
    }

    const authorId = Number(post.author);
    const explicitName = Number.isInteger(authorId) && authorId > 0
      ? String(usersById.get(authorId)?.name || "").trim()
      : "";
    const normalizedExplicitName = normalizedExactPersonName(explicitName);
    let attributedName: string | null = null;
    if (explicitName) {
      if (!targetName || normalizedExplicitName !== targetName) continue;
      attributedName = explicitName;
    } else if (Number.isInteger(authorId) && authorId > 0 && mixedAuthorship) {
      // A mixed-authorship site never owner-attributes unidentified writer ids: only the
      // verified owner's own id may inherit the personal-site attribution.
      if (ownerAuthorId === null || authorId !== ownerAuthorId) continue;
      attributedName = (options?.authorName || "").trim() || null;
    } else if (allowOwnerAttribution) {
      attributedName = (options?.authorName || "").trim() || null;
    } else {
      continue;
    }

    const title = wordPressRenderedText(post.title);
    if (!title) continue;
    seen.add(canonical.toLowerCase());
    const publishedAt = typeof post.date_gmt === "string" && post.date_gmt.trim()
      ? `${post.date_gmt.trim()}Z`
      : null;
    const summary = wordPressRenderedText(post.excerpt).slice(0, 500) || null;
    articles.push({
      title,
      url: canonical,
      published_at: publishedAt,
      summary,
      source_domain: canonicalHost,
      source_name: sourceName || canonicalHost,
      author_name: attributedName,
      byline_authors: attributedName ? [attributedName] : [],
      evidence_url: post.evidencePageUrl || defaultEvidenceUrl,
      evidence_source_url: canonicalOrigin,
    });
  }
  return articles;
}

interface GhostApiPost {
  url?: string;
  slug?: string;
  title?: string;
  published_at?: string;
  custom_excerpt?: string;
  feature_image?: string;
  authors?: Array<{ name?: string }>;
  evidencePageUrl?: string;
}

const GHOST_API_KEY_RE = /(?:data-key|key)\s*=\s*"([a-f0-9]{26})"/i;
const GHOST_ARCHIVE_PAGE_TIMEOUT_MS = 15_000;

function extractGhostContentApiKey(html: string | null | undefined): string | null {
  if (!html || !/ghost/i.test(html)) return null;
  const match = html.match(GHOST_API_KEY_RE);
  return match ? match[1] : null;
}

function ghostApiPostsEndpoint(canonicalOrigin: string, apiKey: string, pageNumber: number): string | null {
  try {
    const url = new URL(`${canonicalOrigin.replace(/\/+$/, "")}/ghost/api/content/posts/`);
    url.searchParams.set("key", apiKey);
    url.searchParams.set("include", "authors");
    url.searchParams.set("limit", "100");
    url.searchParams.set("page", String(pageNumber));
    url.searchParams.set("fields", "title,url,slug,published_at,custom_excerpt,feature_image");
    return url.toString();
  } catch {
    return null;
  }
}

function ghostApiPostsToArticles(
  posts: GhostApiPost[],
  canonicalOrigin: string,
  domain: string,
  sourceName: string | null,
  options: { isPersonalSite?: boolean; authorName?: string | null } | undefined
): ResolvedAuthorArticle[] {
  const targetName = normalizedExactPersonName(options?.authorName);
  const canonicalHost = normalizeRegistryDomain(domain);
  const articles: ResolvedAuthorArticle[] = [];
  const seen = new Set<string>();
  for (const post of posts) {
    const rawLink = typeof post.url === "string" ? post.url.trim() : "";
    if (!rawLink) continue;
    const canonical = canonicalizeArticleUrlForDedup(rawLink);
    if (!canonical || seen.has(canonical.toLowerCase())) continue;
    try {
      const postHost = normalizeRegistryDomain(new URL(canonical).hostname);
      if (postHost !== canonicalHost && !postHost.endsWith(`.${canonicalHost}`)) continue;
    } catch {
      continue;
    }
    seen.add(canonical.toLowerCase());
    // Ghost carries first-party per-post byline evidence inside the API response itself:
    // every post's authors array is authoritative, so no owner-attribution guesswork is
    // needed or permitted. Exact normalized matching decides admission on every site kind.
    const bylineAuthors = (post.authors || [])
      .map((author) => (author?.name || "").trim())
      .filter((name) => name.length > 0);
    if (targetName) {
      const matched = bylineAuthors.some((name) => normalizedExactPersonName(name) === targetName);
      if (!matched) continue;
    }
    const primaryByline = targetName
      ? bylineAuthors.find((name) => normalizedExactPersonName(name) === targetName) || bylineAuthors[0] || null
      : bylineAuthors[0] || null;

    articles.push({
      url: canonical,
      title: (post.title || "").trim() || canonical,
      author_name: primaryByline || (options?.authorName || "").trim() || null,
      byline_authors: bylineAuthors.length > 0 ? bylineAuthors : undefined,
      published_at: typeof post.published_at === "string" ? post.published_at : null,
      summary: typeof post.custom_excerpt === "string" ? post.custom_excerpt.trim().slice(0, 500) : null,
      cover_image_url: typeof post.feature_image === "string" ? post.feature_image : null,
      source_domain: domain,
      source_name: sourceName,
      evidence_url: post.evidencePageUrl || canonicalOrigin,
      evidence_source_url: post.evidencePageUrl || canonicalOrigin,
    });
  }
  return articles;
}


// A definitive negative answer (404/410) proves the platform archive endpoint does not
// exist on this site and must NOT be ledgered as incomplete recall. Only transient or
// environmental failures (429/5xx/timeout/network/403 egress blocks) belong in the
// continuation ledger, because they say nothing about the archive's existence.
function isDefinitiveArchiveProbeNegative(status: number | undefined): boolean {
  return status === 404 || status === 410;
}

function isRetryableArchiveProbeFailure(status: number | undefined): boolean {
  // Transport timeout/network failure has no HTTP status and is always retryable.
  // 403 is not proof of absence either: bot/WAF interstitials can be transient or
  // adapter-specific, so it must remain incomplete rather than masquerading as exhaustion.
  return status === undefined || status === 403 || status === 408 || status === 425 || status === 429 || status >= 500;
}

interface SubstackArchivePost {
  canonical_url?: string;
  title?: string;
  post_date?: string;
  description?: string;
  cover_image?: string;
  type?: string;
  publishedBylines?: Array<{ name?: string; handle?: string; id?: number | string; is_primary?: boolean }>;
  evidencePageUrl?: string;
}

const SUBSTACK_ARCHIVE_PAGE_TIMEOUT_MS = 15_000;
const SUBSTACK_ARCHIVE_MAX_PAGES = Math.max(1, Math.ceil(MAX_PERSISTED_AUTHOR_ARTICLES / 12));

function isSubstackHostedSite(domain: string, homepageHtml: string | null | undefined): boolean {
  const host = normalizeRegistryDomain(domain);
  if (host === "substack.com" || host.endsWith(".substack.com")) return true;
  return typeof homepageHtml === "string" && homepageHtml.includes("substackcdn.com");
}

function substackArchiveEndpoint(canonicalOrigin: string, cursor: string | null): string | null {
  try {
    const url = new URL(`${canonicalOrigin.replace(/\/+$/, "")}/api/v1/archive`);
    url.searchParams.set("sort", "new");
    url.searchParams.set("limit", "20");
    if (cursor) url.searchParams.set("cursor", cursor);
    return url.toString();
  } catch {
    return null;
  }
}

function substackPostsToArticles(
  posts: SubstackArchivePost[],
  domain: string,
  sourceName: string | null,
  options: { isPersonalSite?: boolean; authorName?: string | null } | undefined,
  evidencePageUrl: string
): ResolvedAuthorArticle[] {
  const targetName = normalizedExactPersonName(options?.authorName);
  const canonicalHost = normalizeRegistryDomain(domain);
  const articles: ResolvedAuthorArticle[] = [];
  const seen = new Set<string>();
  for (const post of posts) {
    // restack/thread rows are non-original non-editorial entries: restacks republish
    // another author's work and threads are discussion posts. Neither is a bibliography
    // work regardless of byline exactness; they belong in the excluded_non_article ledger.
    const postType = typeof (post as { type?: unknown }).type === "string" ? ((post as { type: string }).type) : "";
    if (postType === "restack" || postType === "thread") continue;
    const rawLink = typeof post.canonical_url === "string" ? post.canonical_url.trim() : "";
    if (!rawLink) continue;
    const canonical = canonicalizeArticleUrlForDedup(rawLink);
    if (!canonical || seen.has(canonical.toLowerCase())) continue;
    try {
      const postHost = normalizeRegistryDomain(new URL(canonical).hostname);
      // Custom-domain publications: posts canonicalize to the custom domain
      // (www.publicnotice.co) while the archive endpoint lives on the substack
      // subdomain. exactAuthorCanonicalHosts carries every verified host for this
      // publication (seed host + redirect-resolved custom domain).
      const acceptedHosts = (options as { exactAuthorCanonicalHosts?: string[] } | undefined)?.exactAuthorCanonicalHosts;
      if (acceptedHosts && acceptedHosts.length > 0) {
        if (!acceptedHosts.some((h) => postHost === h || postHost.endsWith(`.${h}`))) continue;
      } else if (postHost !== canonicalHost && !postHost.endsWith(`.${canonicalHost}`)) continue;
    } catch {
      continue;
    }
    seen.add(canonical.toLowerCase());
    // Substack archive responses carry first-party per-post byline objects
    // (publishedBylines with name/handle/role). Exact normalized matching decides
    // admission; coauthored posts admit the target but never erase the other bylines.
    const bylineAuthors = (post.publishedBylines || [])
      .map((byline) => (byline?.name || "").trim())
      .filter((name) => name.length > 0);

    if (targetName) {
      const matched = bylineAuthors.some((name) => normalizedExactPersonName(name) === targetName);
      if (!matched) continue;
    }
    const primaryByline = targetName
      ? bylineAuthors.find((name) => normalizedExactPersonName(name) === targetName) || bylineAuthors[0] || null
      : bylineAuthors[0] || null;

    // Namesake-safe platform-person key: the first-party byline HANDLE/ID is person-level
    // identity on the publication — immune to display-name collisions. Persisted on the row
    // so publisher-edge reconciliation keys can require it instead of exact-name alone.
    const targetBylineObj = primaryByline
      ? (post.publishedBylines || []).find(
          (byline) => normalizedExactPersonName(String(byline?.name || "")) === normalizedExactPersonName(primaryByline)
        )
      : null;
    const targetBylineHandle = targetBylineObj
      ? String((targetBylineObj as { handle?: string }).handle || "").trim().toLowerCase() || null
      : null;
    // Numeric platform user id is the immutable person key (handles can change) — prefer it
    // for publisher-edge identity resolution, handle is fallback/corroborating evidence.
    const rawBylineId = targetBylineObj ? (targetBylineObj as { id?: number | string }).id : null;
    const targetBylineUserId = rawBylineId !== null && rawBylineId !== undefined && String(rawBylineId).trim()
      ? String(rawBylineId).trim()
      : null;
    articles.push({
      url: canonical,
      title: (post.title || "").trim() || canonical,
      author_name: primaryByline || (options?.authorName || "").trim() || null,
      ...(targetBylineHandle ? { substack_byline_handle: targetBylineHandle } : {}),
      ...(targetBylineUserId ? { substack_user_id: targetBylineUserId } : {}),
      byline_authors: bylineAuthors.length > 0 ? bylineAuthors : undefined,
      published_at: typeof post.post_date === "string" ? post.post_date : null,
      summary: typeof post.description === "string" ? post.description.trim().slice(0, 500) : null,
      cover_image_url: typeof post.cover_image === "string" ? post.cover_image : null,
      content_kind: post.type === "podcast" ? "podcast" : "newsletter",
      source_domain: domain,
      source_name: sourceName,
      evidence_url: post.evidencePageUrl || evidencePageUrl,
      evidence_source_url: post.evidencePageUrl || evidencePageUrl,
    });
  }
  return articles;
}

export const substackWalkTelemetryByDomain = new Map<string, Record<string, unknown>>();

// CSPRNG-backed jitter: retry/pacing jitter must not use Math.random (deploy-gated
// anti-pattern and non-cryptographic). Uniformly distributed in [0, bound).
function cryptoJitterMs(bound: number): number {
  const buf = new Uint32Array(1);
  crypto.getRandomValues(buf);
  return Math.floor((buf[0] / 0xffffffff) * bound);
}

export async function discoverSubstackArchiveApiArticles(
  canonicalOrigin: string,
  domain: string,
  sourceName: string | null,
  options: { isPersonalSite?: boolean; authorName?: string | null; resumeCursor?: string | null; deadlineMs?: number | null } | undefined,
  homepageHtml: string | null | undefined
): Promise<{ articles: ResolvedAuthorArticle[]; fetchedUrls: string[]; incompleteArchiveUrls: string[]; walkTelemetry?: Record<string, unknown> }> {
  const archiveDeadlineMs = typeof options?.deadlineMs === "number" ? options.deadlineMs : null;
  const firstUrl = substackArchiveEndpoint(canonicalOrigin, null);
  if (!firstUrl) return { articles: [], fetchedUrls: [], incompleteArchiveUrls: [] };
  // A cursor-resumed continuation is already positive proof of the host's Substack
  // machinery — the ledger token could only exist from a prior successful walk. Skip
  // detection probing entirely so resume never re-requests the page-1 shape.
  let detected = (typeof options?.resumeCursor === "string" && options.resumeCursor) ? true : isSubstackHostedSite(domain, homepageHtml);
  if (!detected) {
    // Structural probe fallback: custom-domain Substack publications do not always expose
    // the substackcdn marker in the fetched homepage (redirect chains, compressed/JS shells,
    // fetch failure). A 200 JSON array from the machine-readable archive endpoint is itself
    // first-party proof the host is Substack-backed — probe once rather than silently
    // skipping the only exhaustive recall path. Failure is a closed negative, not a guess.
    try {
      const probe = await fetch(firstUrl, {
        headers: { Accept: "application/json", "User-Agent": USER_AGENT },
        signal: AbortSignal.timeout(10000),
      });
      if (probe.ok) {
        const body = await probe.text();
        // Positive shape proof: the archive payload is a JSON object carrying a posts
        // array (or a bare array of posts). Any other JSON/HTML is a closed negative.
        try {
          const parsed = JSON.parse(body);
          detected = Array.isArray(parsed) || Array.isArray((parsed as { posts?: unknown[] })?.posts);
        } catch {
          detected = false;
        }
      }
    } catch {
      detected = false;
    }
    if (!detected) {
      return { articles: [], fetchedUrls: [], incompleteArchiveUrls: [] };
    }
  }
  // Custom-domain resolution: if the seed origin redirects to a different host
  // (aaronrupar.substack.com -> www.publicnotice.co), posts canonicalize there.
  // Both hosts are verified identities of the same publication.
  try {
    const probe = await fetch(canonicalOrigin, { method: "HEAD", redirect: "follow" });
    const finalHost = normalizeRegistryDomain(new URL(probe.url).hostname);
    const seedHost = normalizeRegistryDomain(new URL(canonicalOrigin).hostname);
    if (finalHost && seedHost && finalHost !== seedHost) {
      const opts = (options ?? {}) as { exactAuthorCanonicalHosts?: string[] };
      opts.exactAuthorCanonicalHosts = Array.from(new Set([seedHost, finalHost]));
      options = { ...(options ?? {}), ...opts };
    }
  } catch {
    // resolution failure is non-fatal — single-host fallback applies
  }
  const resumeCursor = typeof options?.resumeCursor === "string" && options.resumeCursor ? options.resumeCursor : null;
  const ssStatus: { status?: number } = {};
  const first = resumeCursor ? null : await fetchJsonWithTimeout(firstUrl, SUBSTACK_ARCHIVE_PAGE_TIMEOUT_MS, ssStatus);
  const firstJson = first?.json as { posts?: unknown; nextCursor?: unknown } | null;
  if (!resumeCursor && (!first || !firstJson || !Array.isArray(firstJson.posts))) {
    // A failed first probe is not proof of a small archive: fail closed into the
    // incomplete ledger so continuation waves can retry instead of freezing at the
    // feed first-page cap.
    return {
      articles: [],
      fetchedUrls: [],
      incompleteArchiveUrls: isRetryableArchiveProbeFailure(ssStatus.status) && firstUrl ? [firstUrl] : [],
    };
  }

  const walkStartedMs = Date.now();
  let walkPagesRequested = resumeCursor ? 0 : 1;
  let walkStopReason = "unknown";
  const pages: Array<{ json: { posts?: unknown; nextCursor?: unknown }; finalUrl: string }> =
    firstJson && first ? [{ json: firstJson, finalUrl: first.finalUrl }] : [];
  const fetchedUrls: string[] = [];
  const incompleteArchiveUrls: string[] = [];
  let cursor = resumeCursor
    ? resumeCursor
    : firstJson && typeof firstJson.nextCursor === "string" && firstJson.nextCursor
      ? firstJson.nextCursor
      : null;
  while (cursor && pages.length < SUBSTACK_ARCHIVE_MAX_PAGES) {
    // Wall-clock deadline: stop STARTING new pages here. The current cursor remains
    // unconsumed, so the incomplete-ledger continuation path below persists it exactly
    // and the next chunk resumes at this cursor rather than restarting.
    if (archiveDeadlineMs !== null && Date.now() >= archiveDeadlineMs) {
      walkStopReason = "deadline_exceeded";
      break;
    }
    const url = substackArchiveEndpoint(canonicalOrigin, cursor);
    if (!url) break;
    // Substack rate-limits rapid-fire archive pagination: 40+ pages inside 15 seconds
    // draws sustained 429s that retry-backoff cannot outrun. Pacing the walk keeps deep
    // archives reachable; 67 pages at ~350ms costs ~24s, well within enrichment budgets.
    await new Promise((resolve) => setTimeout(resolve, 700 + cryptoJitterMs(250)));
    // Transient failures (429/timeout/5xx) must not silently truncate deep archives:
    // retry each page with backoff before breaking the cursor chain. Only sustained
    // failure breaks — and then the incomplete ledger preserves honest continuation.
    let page = await fetchJsonWithTimeout(url, SUBSTACK_ARCHIVE_PAGE_TIMEOUT_MS);
    let pageJson = page?.json as { posts?: unknown; nextCursor?: unknown } | null;
    for (let attempt = 0; attempt < 3 && (!page || !pageJson || !Array.isArray(pageJson.posts)); attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 800 * (attempt + 1) + cryptoJitterMs(400)));
      page = await fetchJsonWithTimeout(url, SUBSTACK_ARCHIVE_PAGE_TIMEOUT_MS);
      pageJson = page?.json as { posts?: unknown; nextCursor?: unknown } | null;
    }
    walkPagesRequested += 1;
    if (!page || !pageJson || !Array.isArray(pageJson.posts)) {
      // Sustained 429/timeout/network failure mid-pagination: the cursor chain is broken
      // but NOT exhausted. Recording the failing page URL keeps the ledger honest; a later
      // wave re-probes the archive rather than treating the partial recall as complete.
      incompleteArchiveUrls.push(url);
      walkStopReason = "sustained_page_failure";
      break;
    }
    pages.push({ json: pageJson, finalUrl: page.finalUrl });
    cursor = typeof pageJson.nextCursor === "string" && pageJson.nextCursor ? pageJson.nextCursor : null;
    if (!Array.isArray(pageJson.posts) || (pageJson.posts as unknown[]).length === 0) {
      // An empty results page is only positive exhaustion when the cursor is genuinely
      // null (terminal_nextcursor_null semantics). An empty page carrying a live cursor
      // is an anomaly the walk cannot prove terminal — it becomes retryable continuation.
      if (cursor) {
        incompleteArchiveUrls.push(url);
        walkStopReason = "empty_page_with_live_cursor";
      } else {
        walkStopReason = "terminal_nextcursor_null";
      }
      break;
    }
    if (!cursor) walkStopReason = "terminal_nextcursor_null";
  }
  if (walkStopReason === "deadline_exceeded") {
    // Deadline-resume invariant: the loop breaks BEFORE consuming the live cursor, so the
    // exact unconsumed continuation token must enter the ledger here — otherwise the chunk
    // boundary silently loses all remaining recall (live-review evidence: 7s deadline,
    // stop_reason deadline_exceeded, ledger empty).
    if (cursor) {
      const continuationUrl = substackArchiveEndpoint(canonicalOrigin, cursor);
      if (continuationUrl) incompleteArchiveUrls.push(continuationUrl);
    }
  } else if (walkStopReason === "unknown") {
    // Hitting the page cap with a live cursor is truncation, never exhaustion: the
    // continuation URL must enter the retryable incomplete ledger so completed status
    // can never be claimed from a partial walk.
    if (cursor) {
      const continuationUrl = substackArchiveEndpoint(canonicalOrigin, cursor);
      if (continuationUrl) incompleteArchiveUrls.push(continuationUrl);
      walkStopReason = "max_pages_cap";
    } else {
      walkStopReason = "terminal_nextcursor_null";
    }
  }
  const walkTelemetry = {
    pages_requested: walkPagesRequested,
    pages_succeeded: pages.length,
    terminal: walkStopReason === "terminal_nextcursor_null",
    stop_reason: walkStopReason,
    last_cursor: cursor,
    elapsed_ms: Date.now() - walkStartedMs,
    max_pages_constant: SUBSTACK_ARCHIVE_MAX_PAGES,
    request_url_pattern: substackArchiveEndpoint(canonicalOrigin, null),
    page_size: 20,
  };

  const posts: SubstackArchivePost[] = [];
  for (const page of pages) {
    const pagePosts = page.json.posts;
    if (!Array.isArray(pagePosts)) continue;
    fetchedUrls.push(page.finalUrl);
    posts.push(...(pagePosts as SubstackArchivePost[]).map((post) => ({ ...post, evidencePageUrl: page.finalUrl })));
  }
  if (posts.length === 0) return { articles: [], fetchedUrls, incompleteArchiveUrls, walkTelemetry };
  return {
    articles: substackPostsToArticles(posts, domain, sourceName, options, canonicalOrigin),
    fetchedUrls,
    incompleteArchiveUrls,
    walkTelemetry,
  };
}

async function discoverGhostApiArticles(
  canonicalOrigin: string,
  domain: string,
  sourceName: string | null,
  options: { isPersonalSite?: boolean; authorName?: string | null; deadlineMs?: number | null } | undefined,
  homepageHtml: string | null | undefined
): Promise<{ articles: ResolvedAuthorArticle[]; fetchedUrls: string[]; incompleteArchiveUrls: string[] }> {
  const apiKey = extractGhostContentApiKey(homepageHtml);
  if (!apiKey) return { articles: [], fetchedUrls: [], incompleteArchiveUrls: [] };
  const firstUrl = ghostApiPostsEndpoint(canonicalOrigin, apiKey, 1);
  if (!firstUrl) return { articles: [], fetchedUrls: [], incompleteArchiveUrls: [] };
  const ghostStatus: { status?: number } = {};
  const first = await fetchJsonWithTimeout(firstUrl, GHOST_ARCHIVE_PAGE_TIMEOUT_MS, ghostStatus);
  const firstJson = first?.json as { posts?: unknown; meta?: { pagination?: { pages?: unknown } } } | null;
  if (!first || !firstJson || !Array.isArray(firstJson.posts)) {
    return {
      articles: [],
      fetchedUrls: [],
      incompleteArchiveUrls: isRetryableArchiveProbeFailure(ghostStatus.status) && firstUrl ? [firstUrl] : [],
    };
  }

  const totalPages = Number(firstJson.meta?.pagination?.pages || 1);
  const maxPages = Math.max(
    1,
    Math.min(Math.ceil(MAX_PERSISTED_AUTHOR_ARTICLES / 100), Number.isFinite(totalPages) ? totalPages : 1)
  );
  const pages: Array<{ json: unknown; finalUrl: string }> = [first];
  const incompleteArchiveUrls: string[] = [];
  const ghostWalkDeadlineMs = typeof options?.deadlineMs === "number" ? options.deadlineMs : null;
  for (let pageNumber = 2; pageNumber <= maxPages; pageNumber += 1) {
    const url = ghostApiPostsEndpoint(canonicalOrigin, apiKey, pageNumber);
    if (url && ghostWalkDeadlineMs !== null && Date.now() >= ghostWalkDeadlineMs) {
      incompleteArchiveUrls.push(url);
      break;
    }
    if (!url) continue;
    const page = await fetchJsonWithTimeout(url, GHOST_ARCHIVE_PAGE_TIMEOUT_MS);
    if (!page || !Array.isArray((page.json as { posts?: unknown })?.posts)) {
      incompleteArchiveUrls.push(url);
      break;
    }
    pages.push(page);
  }

  const posts: GhostApiPost[] = [];
  const fetchedUrls: string[] = [];
  for (const page of pages) {
    const pagePosts = (page.json as { posts?: GhostApiPost[] }).posts;
    if (!Array.isArray(pagePosts)) continue;
    fetchedUrls.push(page.finalUrl);
    posts.push(...pagePosts.map((post) => ({ ...post, evidencePageUrl: page.finalUrl })));
  }
  if (posts.length === 0) return { articles: [], fetchedUrls, incompleteArchiveUrls };
  return {
    articles: ghostApiPostsToArticles(posts, canonicalOrigin, domain, sourceName, options),
    fetchedUrls,
    incompleteArchiveUrls,
  };
}

async function discoverWordPressApiArticles(
  canonicalOrigin: string,
  domain: string,
  sourceName: string | null,
  options?: { isPersonalSite?: boolean; authorName?: string | null; deadlineMs?: number | null }
): Promise<{ articles: ResolvedAuthorArticle[]; fetchedUrls: string[]; incompleteArchiveUrls: string[] }> {
  const wpWalkDeadlineMs = typeof options?.deadlineMs === "number" ? options.deadlineMs : null;
  const firstUrl = wordPressPostsEndpoint(canonicalOrigin, 1);
  if (!firstUrl) return { articles: [], fetchedUrls: [], incompleteArchiveUrls: [] };
  const wpStatus: { status?: number } = {};
  const first = await fetchJsonWithTimeout(firstUrl, WORDPRESS_ARCHIVE_PAGE_TIMEOUT_MS, wpStatus);
  if (!first || !Array.isArray(first.json)) {
    return {
      articles: [],
      fetchedUrls: [],
      incompleteArchiveUrls: isRetryableArchiveProbeFailure(wpStatus.status) && firstUrl ? [firstUrl] : [],
    };
  }

  const totalPagesHeader = Number(first.headers.get("x-wp-totalpages") || "1");
  const maxPages = Math.max(1, Math.min(Math.ceil(MAX_PERSISTED_AUTHOR_ARTICLES / 100), Number.isFinite(totalPagesHeader) ? totalPagesHeader : 1));
  const pages: Array<{ json: unknown; finalUrl: string; headers: Headers }> = [first];
  const incompleteArchiveUrls: string[] = [];
  for (let pageNumber = 2; pageNumber <= maxPages; pageNumber += 1) {
    const url = wordPressPostsEndpoint(canonicalOrigin, pageNumber);
    if (!url) continue;
    if (wpWalkDeadlineMs !== null && Date.now() >= wpWalkDeadlineMs) {
      // Deadline-truncated pagination: the next unfetched page is the exact structurally
      // supported continuation — the chain resumes here, never restarts.
      incompleteArchiveUrls.push(url);
      break;
    }
    const page = await fetchJsonWithTimeout(url, WORDPRESS_ARCHIVE_PAGE_TIMEOUT_MS);
    if (!page) {
      incompleteArchiveUrls.push(url);
      break;
    }
    pages.push(page);
  }

  const posts: WordPressApiPost[] = [];
  const fetchedUrls: string[] = [];
  for (const page of pages) {
    if (!Array.isArray(page.json)) continue;
    fetchedUrls.push(page.finalUrl);
    posts.push(...(page.json as WordPressApiPost[]).map((post) => ({ ...post, evidencePageUrl: page.finalUrl })));
  }
  if (posts.length === 0) return { articles: [], fetchedUrls, incompleteArchiveUrls };

  const authorIds = Array.from(new Set(
    posts
      .map((post) => Number(post.author))
      .filter((id) => Number.isInteger(id) && id > 0)
  ));
  const usersById = await fetchWordPressApiAuthorMap(canonicalOrigin, authorIds);
  const articles = wordPressApiPostsToArticles(
    posts,
    usersById,
    canonicalOrigin,
    domain,
    sourceName,
    options,
    first.finalUrl
  );

  return { articles, fetchedUrls, incompleteArchiveUrls };
}

export async function discoverHtmlIndexArticlesWithPagination(
  canonicalOrigin: string,
  homepagePage: { html: string; finalUrl: string } | null,
  discoveredIndexUrls: string[],
  domain: string,
  sourceName: string | null,
  options?: { isPersonalSite?: boolean; authorName?: string | null; resumeCursor?: string | null; deadlineMs?: number | null }
): Promise<{
  articles: ResolvedAuthorArticle[];
  fetchedUrls: string[];
  nextArchiveUrls: string[];
}> {
  const candidateUrls: string[] = [];
  const seen = new Set<string>();
  for (const url of discoveredIndexUrls) {
    const key = url.toLowerCase().replace(/\/+$/, "");
    if (!seen.has(key)) {
      seen.add(key);
      candidateUrls.push(url);
    }
  }
  for (const path of COMMON_INDEX_PATHS) {
    const url = `${canonicalOrigin}${path}`;
    const key = url.toLowerCase().replace(/\/+$/, "");
    if (!seen.has(key)) {
      seen.add(key);
      candidateUrls.push(url);
    }
  }

  const targetUrls = candidateUrls.slice(0, 6);

  const fetchedUrls: string[] = [];
  const nextArchiveUrls: string[] = [];
  const collectedArticles: ResolvedAuthorArticle[] = [];
  const collectedKeys = new Set<string>();
  const appendUniqueExtracted = (items: ReadonlyArray<ResolvedAuthorArticle>, evidencePageUrl?: string | null) => {
    for (const item of items) {
      const article = evidencePageUrl
        ? {
            ...item,
            evidence_url: item.evidence_url || evidencePageUrl,
            evidence_source_url: item.evidence_source_url || item.evidence_url || evidencePageUrl,
          }
        : item;
      const canonical = canonicalizeArticleUrlForDedup(article.url) || article.url;
      const key = canonical.toLowerCase().replace(/\/+$/, "");
      if (!key || collectedKeys.has(key)) continue;
      collectedKeys.add(key);
      collectedArticles.push(article);
    }
  };
  const targetName = normalizedExactPersonName(options?.authorName);
  const countRelevantEditorialWorks = () => {
    if (options?.isPersonalSite !== false || !targetName) {
      return countEditorialBibliographyWorks(collectedArticles);
    }
    return countEditorialBibliographyWorks(
      collectedArticles.filter((article) =>
        normalizedExactPersonName(article.author_name || "") === targetName ||
        (article.byline_authors || []).some((byline) => normalizedExactPersonName(byline) === targetName)
      )
    );
  };

  const wordPressIndex = await discoverWordPressApiArticles(canonicalOrigin, domain, sourceName, options);
  fetchedUrls.push(...wordPressIndex.fetchedUrls);
  nextArchiveUrls.push(...wordPressIndex.incompleteArchiveUrls);
  appendUniqueExtracted(wordPressIndex.articles, canonicalOrigin);

  if (wordPressIndex.articles.length === 0) {
    // Ghost CMS carries the same machine-readable exhaustive archive evidence as WP REST:
    // a public content API key embedded in the site's own pages, paginated posts with
    // first-party byline arrays. Feed-first-page harvesting alone would cap recall at ~20
    // posts on exactly the long-running independent publications Issue #12 cares about.
    const ghostIndex = await discoverGhostApiArticles(
      canonicalOrigin, domain, sourceName, options, homepagePage?.html
    );
    fetchedUrls.push(...ghostIndex.fetchedUrls);
    nextArchiveUrls.push(...ghostIndex.incompleteArchiveUrls);
    appendUniqueExtracted(ghostIndex.articles, canonicalOrigin);
  }

  // Substack carries the same machine-readable exhaustive archive evidence as WP REST
  // and the Ghost content API: a public cursor-paginated archive endpoint whose posts
  // embed first-party publishedBylines. Feed-first-page harvesting alone would cap
  // recall at ~20 posts on exactly the long-running independent publications Issue #12
  // cares about; mid-pagination failure is ledgered as incomplete, never as exhausted.
  {
    const substackIndex = await discoverSubstackArchiveApiArticles(
      canonicalOrigin, domain, sourceName, options, homepagePage?.html
    );
    if (substackIndex.walkTelemetry) {
      substackWalkTelemetryByDomain.set(domain, {
        ...substackIndex.walkTelemetry,
        articles_returned: substackIndex.articles.length,
      });
    }
    fetchedUrls.push(...substackIndex.fetchedUrls);
    nextArchiveUrls.push(...substackIndex.incompleteArchiveUrls);
    appendUniqueExtracted(substackIndex.articles, canonicalOrigin);
  }

  if (countRelevantEditorialWorks() < MIN_SUFFICIENT_ARTICLES) {
    const pages = await Promise.all(targetUrls.map((url) => fetchHtmlWithTimeout(url, PAGE_FETCH_TIMEOUT_MS, MAX_AUTHOR_ARCHIVE_HTML_CHARS)));
    for (let i = 0; i < pages.length; i += 1) {
      const page = pages[i];
      if (!page) continue;
      fetchedUrls.push(targetUrls[i], page.finalUrl);
      nextArchiveUrls.push(...extractPaginationLinksFromHtml(page.html, page.finalUrl, domain));
      appendUniqueExtracted(extractArticlesFromHtml(page.html, page.finalUrl, domain, sourceName, options), page.finalUrl);
      if (countRelevantEditorialWorks() >= MIN_SUFFICIENT_ARTICLES) break;
    }
  }

  if (homepagePage) {
    fetchedUrls.push(homepagePage.finalUrl);
    nextArchiveUrls.push(
      ...extractPaginationLinksFromHtml(homepagePage.html, homepagePage.finalUrl, domain)
    );
    if (countRelevantEditorialWorks() < MIN_COMPLETED_ARTICLES) {
      appendUniqueExtracted(
        extractArticlesFromHtml(homepagePage.html, homepagePage.finalUrl, domain, sourceName, options),
        homepagePage.finalUrl
      );
    }
  }

  return { articles: collectedArticles, fetchedUrls, nextArchiveUrls };
}

function isExactGoogleNewsAuthorArchiveCandidate(
  title: string,
  candidateUrl: string,
  authorName: string
): boolean {
  const targetName = normalizedExactPersonName(authorName);
  const candidateName = normalizedExactPersonName(title);
  return Boolean(
    targetName &&
      candidateName === targetName &&
      isAuthorScopedFeedUrl(candidateUrl, authorName) &&
      validateSafePublicHttpUrl(candidateUrl).ok
  );
}

async function fetchExactStructuredAuthorArticle(
  candidateUrl: string,
  authorName: string,
  fallbackDomain: string,
  provenanceUrl?: string | null
): Promise<ResolvedAuthorArticle | null> {
  const page = await fetchHtmlWithTimeout(candidateUrl, 2_500).catch(() => null);
  if (!page) return null;
  const signals = extractSignalsFromHtml(page.html, page.finalUrl, authorName);
  const exactStructuredAuthor =
    structuredAuthorNameForTarget(signals.jsonLdAuthorNames, authorName) ||
    structuredPersonNameForTarget(signals.metaAuthorName, authorName);
  if (!exactStructuredAuthor) return null;
  return {
    title: extractArticleTitleFromHtmlDocument(page.html) || page.finalUrl,
    url: page.finalUrl || candidateUrl,
    published_at: null,
    summary: signals.metaDescription,
    source_domain: extractArticleOwnDomain(page.finalUrl || candidateUrl, fallbackDomain),
    source_name: signals.ogSiteName || extractArticleOwnDomain(page.finalUrl || candidateUrl, fallbackDomain),
    cover_image_url: signals.ogImageUrl,
    content_kind: "article",
    author_name: exactStructuredAuthor,
    evidence_url: page.finalUrl || candidateUrl,
    evidence_source_url: provenanceUrl || page.finalUrl || candidateUrl,
    author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
  };
}

async function verifyGoogleNewsRecallCandidates(
  env: AuthorResolveEnv | undefined,
  candidates: ResolvedAuthorArticle[],
  context: {
    authorName: string;
    primaryDomain: string;
    bio?: string | null;
    knownTitles?: string[];
  }
): Promise<{ accepted: ResolvedAuthorArticle[]; unevaluated: Array<Pick<ResolvedAuthorArticle, "url">>; incomplete: boolean }> {
  const verification = await verifyCrossWebCandidatesWithJev(
    env,
    candidates.map((candidate) => ({
      title: candidate.title,
      url: candidate.url,
      published_at: candidate.published_at ?? null,
      summary: candidate.summary ?? null,
      source_name: candidate.source_name ?? null,
      source_domain: candidate.source_domain ?? null,
      cover_image_url: candidate.cover_image_url ?? null,
      content_kind: candidate.content_kind,
      audio_url: candidate.audio_url ?? null,
      author_name: candidate.author_name ?? null,
    })),
    context,
    { unattributedFallback: "reject", fetchPageEvidence: true, firecrawlEvidenceScrapeLimit: 0 }
  );
  const candidatesByKey = new Map(
    candidates.map((candidate) => [canonicalArticleMatchKey(candidate.url), candidate] as const)
  );
  return {
    accepted: verification.accepted.map((accepted) => {
      const original = candidatesByKey.get(canonicalArticleMatchKey(accepted.url));
      return {
        ...accepted,
        published_at: accepted.published_at || original?.published_at || null,
        source_name: accepted.source_name || original?.source_name || null,
        evidence_url: original?.evidence_url || accepted.url,
        evidence_source_url: original?.evidence_source_url || original?.evidence_url || accepted.url,
        author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      };
    }),
    unevaluated: verification.unevaluated,
    incomplete:
      verification.incomplete ||
      candidates.some(
        (candidate) =>
          candidate.google_news_decode_failed === true &&
          candidate.google_news_decode_reason !== "google_news_decode_not_requested"
      ),
  };
}

function isGoogleNewsRecallEnabled(env?: AuthorResolveEnv | RssHubEnv): boolean {
  return (env?.GOOGLE_NEWS_RECALL_ENABLED || "").trim().toLowerCase() !== "false";
}

const GOOGLE_NEWS_DECODE_CACHE_PREFIX = "authors/google-news-decode/v1/";
const GOOGLE_NEWS_DECODE_CIRCUIT_KEY = "authors/google-news-decode-circuit/v1.json";
const GOOGLE_NEWS_DECODE_POSITIVE_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const GOOGLE_NEWS_DECODE_NEGATIVE_TTL_MS = 24 * 60 * 60 * 1000;
const GOOGLE_NEWS_DECODE_TRANSIENT_TTL_MS = 10 * 60 * 1000;
const GOOGLE_NEWS_DECODE_PER_AUTHOR_BUDGET = 16;
const GOOGLE_NEWS_DECODE_CONCURRENCY = 2;

const GOOGLE_NEWS_CANDIDATE_LEDGER_PREFIX = "authors/google-news-candidates/v1/";
const GOOGLE_NEWS_CANDIDATE_LEDGER_MAX_ENTRIES = 100;
const GOOGLE_NEWS_CANDIDATE_LEDGER_TTL_MS = 30 * 24 * 60 * 60 * 1000;
const GOOGLE_NEWS_LEDGER_HISTORICAL_BONUS_ENTRIES = 8;
const GOOGLE_NEWS_CANDIDATE_RETRY_BASE_MS = 10 * 60 * 1000;
const GOOGLE_NEWS_CANDIDATE_RETRY_MAX_MS = 6 * 60 * 60 * 1000;

type GoogleNewsCandidateVerificationState = "unresolved" | "incomplete" | "accepted" | "rejected";

interface GoogleNewsCandidateLedgerEntry {
  wrapper_url: string;
  title: string;
  source_name: string | null;
  source_url: string | null;
  published_at: string | null;
  first_seen_at: string;
  last_seen_at: string;
  target_url?: string | null;
  decode_reason?: string | null;
  last_decode_attempt_at?: string | null;
  decode_attempt_count?: number;
  verification_state: GoogleNewsCandidateVerificationState;
  verification_updated_at?: string | null;
  verification_attempt_count?: number;
}

interface GoogleNewsCandidateLedger {
  schema_version: 1;
  updated_at: string;
  candidates: GoogleNewsCandidateLedgerEntry[];
}

const googleNewsCandidateLedgerLocks = new Map<string, Promise<unknown>>();

async function withGoogleNewsCandidateLedgerLock<T>(key: string, fn: () => Promise<T>): Promise<T> {
  const previous = googleNewsCandidateLedgerLocks.get(key) || Promise.resolve();
  const next = previous.catch(() => undefined).then(fn);
  googleNewsCandidateLedgerLocks.set(
    key,
    next.catch(() => undefined)
  );
  return next;
}

async function googleNewsCandidateLedgerKey(authorName: string): Promise<string> {
  const normalized = normalizeAuthorKeyName(authorName).toLowerCase();
  return `${GOOGLE_NEWS_CANDIDATE_LEDGER_PREFIX}${await sha256Hex(normalized)}.json`;
}

function googleNewsCandidateLedgerKeyForUrl(rawUrl: string): string {
  return canonicalArticleMatchKey(rawUrl) || rawUrl.trim().toLowerCase();
}

function sanitizeGoogleNewsCandidateLedgerEntry(raw: unknown): GoogleNewsCandidateLedgerEntry | null {
  if (!raw || typeof raw !== "object") return null;
  const value = raw as Record<string, unknown>;
  const wrapperUrl = typeof value.wrapper_url === "string" ? value.wrapper_url.trim() : "";
  const title = typeof value.title === "string" ? value.title.trim() : "";
  const firstSeenAt = typeof value.first_seen_at === "string" ? value.first_seen_at : "";
  const lastSeenAt = typeof value.last_seen_at === "string" ? value.last_seen_at : "";
  const verificationState = value.verification_state;
  if (!wrapperUrl.startsWith("http") || !title || !firstSeenAt || !lastSeenAt) return null;
  if (
    verificationState !== "unresolved" &&
    verificationState !== "incomplete" &&
    verificationState !== "accepted" &&
    verificationState !== "rejected"
  ) {
    return null;
  }
  return {
    wrapper_url: wrapperUrl,
    title,
    source_name: typeof value.source_name === "string" ? value.source_name : null,
    source_url: typeof value.source_url === "string" ? value.source_url : null,
    published_at: typeof value.published_at === "string" ? value.published_at : null,
    first_seen_at: firstSeenAt,
    last_seen_at: lastSeenAt,
    target_url: typeof value.target_url === "string" ? value.target_url : null,
    decode_reason: typeof value.decode_reason === "string" ? value.decode_reason : null,
    last_decode_attempt_at: typeof value.last_decode_attempt_at === "string" ? value.last_decode_attempt_at : null,
    decode_attempt_count: typeof value.decode_attempt_count === "number" && Number.isFinite(value.decode_attempt_count) ? Math.max(0, Math.floor(value.decode_attempt_count)) : 0,
    verification_state: verificationState,
    verification_updated_at: typeof value.verification_updated_at === "string" ? value.verification_updated_at : null,
    verification_attempt_count: typeof value.verification_attempt_count === "number" && Number.isFinite(value.verification_attempt_count) ? Math.max(0, Math.floor(value.verification_attempt_count)) : 0,
  };
}

async function readGoogleNewsCandidateLedger(
  key: string,
  env?: AuthorResolveEnv
): Promise<GoogleNewsCandidateLedger> {
  const empty = { schema_version: 1 as const, updated_at: new Date().toISOString(), candidates: [] };
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return empty;
  try {
    const object = await bucket.get(key);
    if (!object) return empty;
    const parsed = (await object.json()) as { candidates?: unknown };
    const now = Date.now();
    const candidates = (Array.isArray(parsed.candidates) ? parsed.candidates : [])
      .map(sanitizeGoogleNewsCandidateLedgerEntry)
      .filter((entry): entry is GoogleNewsCandidateLedgerEntry => {
        if (!entry) return false;
        const seenMs = Date.parse(entry.last_seen_at);
        return Number.isFinite(seenMs) && now - seenMs < GOOGLE_NEWS_CANDIDATE_LEDGER_TTL_MS;
      })
      .sort((a, b) => {
        const aOpen = a.verification_state === "unresolved" || a.verification_state === "incomplete" ? 0 : 1;
        const bOpen = b.verification_state === "unresolved" || b.verification_state === "incomplete" ? 0 : 1;
        if (aOpen !== bOpen) return aOpen - bOpen;
        return Date.parse(a.first_seen_at) - Date.parse(b.first_seen_at);
      })
      .slice(0, GOOGLE_NEWS_CANDIDATE_LEDGER_MAX_ENTRIES);
    return { schema_version: 1, updated_at: new Date().toISOString(), candidates };
  } catch {
    return empty;
  }
}

async function writeGoogleNewsCandidateLedger(
  key: string,
  ledger: GoogleNewsCandidateLedger,
  env?: AuthorResolveEnv
): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  try {
    await bucket.put(key, JSON.stringify({ ...ledger, updated_at: new Date().toISOString() }), {
      httpMetadata: { contentType: "application/json; charset=utf-8" },
    });
  } catch {
    // Candidate-ledger writes are best-effort; recall correctness must not depend on R2 write latency.
  }
}

function googleNewsLedgerEntryAsFeedEntry(entry: GoogleNewsCandidateLedgerEntry): CanonicalFeedEntry {
  return {
    guid: entry.wrapper_url,
    url: entry.wrapper_url,
    title: entry.title,
    published_at: entry.published_at,
    updated_at: null,
    authors: [],
    primary_author: null,
    summary_html: null,
    summary_text: null,
    content_html: null,
    content_text: null,
    has_full_content: false,
    body_completeness: "empty",
    source_name: entry.source_name,
    source_url: entry.source_url,
    cover_image_url: null,
    enclosures: [],
    podcast: null,
    categories: [],
  };
}

function googleNewsCandidateRetryDelayMs(attemptCount: number): number {
  const exponent = Math.max(0, Math.min(5, attemptCount - 1));
  return Math.min(GOOGLE_NEWS_CANDIDATE_RETRY_MAX_MS, GOOGLE_NEWS_CANDIDATE_RETRY_BASE_MS * 2 ** exponent);
}

function googleNewsCandidateRetryDue(entry: GoogleNewsCandidateLedgerEntry, nowMs: number): boolean {
  if (entry.verification_state === "incomplete") {
    const attemptedMs = Date.parse(entry.verification_updated_at || "");
    if (!Number.isFinite(attemptedMs)) return true;
    return nowMs - attemptedMs >= googleNewsCandidateRetryDelayMs(entry.verification_attempt_count || 1);
  }
  return entry.verification_state === "unresolved";
}

async function prepareGoogleNewsCandidateEntries(
  authorName: string,
  currentEntries: CanonicalFeedEntry[],
  maxEntries: number,
  env?: AuthorResolveEnv
): Promise<{ entries: CanonicalFeedEntry[]; ledgerKey: string | null }> {
  if (!env?.CONTENT_BUCKET) return { entries: currentEntries, ledgerKey: null };
  const ledgerKey = await googleNewsCandidateLedgerKey(authorName);
  return withGoogleNewsCandidateLedgerLock(ledgerKey, async () => {
    const ledger = await readGoogleNewsCandidateLedger(ledgerKey, env);
    const byKey = new Map<string, GoogleNewsCandidateLedgerEntry>();
    for (const entry of ledger.candidates) byKey.set(googleNewsCandidateLedgerKeyForUrl(entry.wrapper_url), entry);
    const nowIso = new Date().toISOString();
    const currentKeys = new Set<string>();
    for (const feedEntry of currentEntries) {
      if (!feedEntry.url.startsWith("http")) continue;
      const key = googleNewsCandidateLedgerKeyForUrl(feedEntry.url);
      currentKeys.add(key);
      const existing = byKey.get(key);
      const deterministicBookReviewRejection = isBookReviewAboutAuthor(feedEntry.title || "", authorName);
      const sourceName = feedEntry.source_name && feedEntry.source_name !== "Google News" ? feedEntry.source_name : null;
      if (existing) {
        if (deterministicBookReviewRejection && existing.verification_state === "unresolved") {
          existing.verification_state = "rejected";
          existing.verification_updated_at = nowIso;
        }
        existing.title = feedEntry.title || existing.title;
        existing.source_name = sourceName || existing.source_name;
        existing.source_url = feedEntry.source_url || existing.source_url;
        existing.published_at = feedEntry.published_at || existing.published_at;
        existing.last_seen_at = nowIso;
      } else {
        const created: GoogleNewsCandidateLedgerEntry = {
          wrapper_url: feedEntry.url,
          title: feedEntry.title || feedEntry.url,
          source_name: sourceName,
          source_url: feedEntry.source_url || null,
          published_at: feedEntry.published_at || null,
          first_seen_at: nowIso,
          last_seen_at: nowIso,
          verification_state: deterministicBookReviewRejection ? "rejected" : "unresolved",
          verification_updated_at: deterministicBookReviewRejection ? nowIso : null,
        };
        byKey.set(key, created);
      }
    }
    ledger.candidates = Array.from(byKey.values())
      .sort((a, b) => {
        const aOpen = a.verification_state === "unresolved" || a.verification_state === "incomplete" ? 0 : 1;
        const bOpen = b.verification_state === "unresolved" || b.verification_state === "incomplete" ? 0 : 1;
        if (aOpen !== bOpen) return aOpen - bOpen;
        return Date.parse(a.first_seen_at) - Date.parse(b.first_seen_at);
      })
      .slice(0, GOOGLE_NEWS_CANDIDATE_LEDGER_MAX_ENTRIES);
    await writeGoogleNewsCandidateLedger(ledgerKey, ledger, env);

    const historicalEntries = ledger.candidates
      .filter((entry) => {
        if (currentKeys.has(googleNewsCandidateLedgerKeyForUrl(entry.wrapper_url))) return false;
        return googleNewsCandidateRetryDue(entry, Date.now());
      })
      .sort((a, b) => Date.parse(a.first_seen_at) - Date.parse(b.first_seen_at))
      .slice(0, GOOGLE_NEWS_LEDGER_HISTORICAL_BONUS_ENTRIES)
      .map(googleNewsLedgerEntryAsFeedEntry);
    const isOpenRecallEntry = (feedEntry: CanonicalFeedEntry): boolean => {
      const ledgerEntry = byKey.get(googleNewsCandidateLedgerKeyForUrl(feedEntry.url));
      if (!ledgerEntry) return true;
      return ledgerEntry.verification_state === "unresolved" || ledgerEntry.verification_state === "incomplete";
    };
    return {
      entries: [...currentEntries, ...historicalEntries]
        .filter(isOpenRecallEntry)
        .slice(0, maxEntries + GOOGLE_NEWS_LEDGER_HISTORICAL_BONUS_ENTRIES),
      ledgerKey,
    };
  });
}

async function finalizeGoogleNewsCandidateLedgerDecode(
  ledgerKey: string | null,
  entries: ReadonlyArray<CanonicalFeedEntry>,
  decodedTargets: ReadonlyArray<GoogleNewsDecodeResult | undefined>,
  env?: AuthorResolveEnv
): Promise<void> {
  if (!ledgerKey || !env?.CONTENT_BUCKET) return;
  await withGoogleNewsCandidateLedgerLock(ledgerKey, async () => {
    const ledger = await readGoogleNewsCandidateLedger(ledgerKey, env);
    const byKey = new Map<string, GoogleNewsCandidateLedgerEntry>();
    for (const entry of ledger.candidates) byKey.set(googleNewsCandidateLedgerKeyForUrl(entry.wrapper_url), entry);
    const nowIso = new Date().toISOString();
    for (let index = 0; index < entries.length; index += 1) {
      const feedEntry = entries[index];
      if (!feedEntry?.url?.startsWith("http")) continue;
      const ledgerEntry = byKey.get(googleNewsCandidateLedgerKeyForUrl(feedEntry.url));
      if (!ledgerEntry) continue;
      const decoded = decodedTargets[index];
      if (!decoded) continue;
      if (decoded.targetUrl) ledgerEntry.target_url = decoded.targetUrl;
      ledgerEntry.decode_reason = decoded.reason || null;
      if (decoded.reason !== "google_news_decode_not_requested" && decoded.reason !== "google_news_decode_budget_exhausted") {
        ledgerEntry.last_decode_attempt_at = nowIso;
        ledgerEntry.decode_attempt_count = (ledgerEntry.decode_attempt_count || 0) + 1;
      }
    }
    await writeGoogleNewsCandidateLedger(ledgerKey, ledger, env);
  });
}

async function markGoogleNewsCandidateVerificationOutcome(
  authorName: string,
  candidates: ReadonlyArray<ResolvedAuthorArticle>,
  verification: {
    accepted: ReadonlyArray<Pick<ResolvedAuthorArticle, "url">>;
    unevaluated?: ReadonlyArray<Pick<ResolvedAuthorArticle, "url">>;
  },
  env?: AuthorResolveEnv
): Promise<void> {
  if (!env?.CONTENT_BUCKET || candidates.length === 0) return;
  const ledgerKey = await googleNewsCandidateLedgerKey(authorName);
  const acceptedKeys = new Set(verification.accepted.map((item) => canonicalArticleMatchKey(item.url)));
  const unevaluatedKeys = new Set((verification.unevaluated || []).map((item) => canonicalArticleMatchKey(item.url)));
  const statesByWrapperKey = new Map<string, GoogleNewsCandidateVerificationState>();
  for (const candidate of candidates) {
    const wrapperUrl = candidate.evidence_url || candidate.url;
    if (!wrapperUrl || !wrapperUrl.startsWith("http")) continue;
    const candidateKey = canonicalArticleMatchKey(candidate.url);
    const state: GoogleNewsCandidateVerificationState = acceptedKeys.has(candidateKey)
      ? "accepted"
      : unevaluatedKeys.has(candidateKey)
        ? "incomplete"
        : "rejected";
    statesByWrapperKey.set(googleNewsCandidateLedgerKeyForUrl(wrapperUrl), state);
  }
  if (statesByWrapperKey.size === 0) return;
  await withGoogleNewsCandidateLedgerLock(ledgerKey, async () => {
    const ledger = await readGoogleNewsCandidateLedger(ledgerKey, env);
    const nowIso = new Date().toISOString();
    for (const entry of ledger.candidates) {
      const state = statesByWrapperKey.get(googleNewsCandidateLedgerKeyForUrl(entry.wrapper_url));
      if (!state) continue;
      entry.verification_state = state;
      entry.verification_updated_at = nowIso;
      entry.verification_attempt_count = (entry.verification_attempt_count || 0) + 1;
    }
    await writeGoogleNewsCandidateLedger(ledgerKey, ledger, env);
  });
}

interface GoogleNewsDecodeResult {
  targetUrl: string | null;
  reason?: string;
  cacheHit?: boolean;
}

interface GoogleNewsDecodeBudget {
  remaining: number;
  inFlightByUrl: Map<string, Promise<GoogleNewsDecodeResult>>;
}

function createGoogleNewsDecodeBudget(maxDecodes = GOOGLE_NEWS_DECODE_PER_AUTHOR_BUDGET): GoogleNewsDecodeBudget {
  return { remaining: Math.max(0, maxDecodes), inFlightByUrl: new Map() };
}

function isTransientGoogleNewsDecodeReason(reason: string | undefined): boolean {
  return Boolean(
    reason &&
      (/google_news_(?:wrapper|decode)_http_(?:429|5\d\d)/.test(reason) ||
        /timeout|error/.test(reason) ||
        reason === "google_news_decode_budget_exhausted")
  );
}

async function googleNewsDecodeCacheKey(articleUrl: string): Promise<string> {
  return `${GOOGLE_NEWS_DECODE_CACHE_PREFIX}${await sha256Hex(articleUrl)}.json`;
}

async function readGoogleNewsDecodeCache(
  key: string,
  env?: AuthorResolveEnv
): Promise<GoogleNewsDecodeResult | null> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return null;
  try {
    const cachedObject = await bucket.get(key);
    if (!cachedObject) return null;
    const cached = (await cachedObject.json()) as { targetUrl?: string | null; reason?: string; cachedAt?: string };
    const ageMs = Date.now() - Date.parse(cached.cachedAt || "");
    const ttlMs = cached.targetUrl
      ? GOOGLE_NEWS_DECODE_POSITIVE_TTL_MS
      : isTransientGoogleNewsDecodeReason(cached.reason)
        ? GOOGLE_NEWS_DECODE_TRANSIENT_TTL_MS
        : GOOGLE_NEWS_DECODE_NEGATIVE_TTL_MS;
    if (Number.isFinite(ageMs) && ageMs >= 0 && ageMs < ttlMs) {
      return { targetUrl: cached.targetUrl || null, reason: cached.reason, cacheHit: true };
    }
  } catch {
    // Cache reads are an optimization; never let them disable recall.
  }
  return null;
}

async function readGoogleNewsDecodeCircuit(env?: AuthorResolveEnv): Promise<{ open: boolean; retryAfterSeconds: number }> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return { open: false, retryAfterSeconds: 0 };
  try {
    const object = await bucket.get(GOOGLE_NEWS_DECODE_CIRCUIT_KEY);
    if (!object) return { open: false, retryAfterSeconds: 0 };
    const parsed = (await object.json()) as { blocked_until?: string };
    const remainingMs = Date.parse(parsed.blocked_until || "") - Date.now();
    if (Number.isFinite(remainingMs) && remainingMs > 0) {
      return { open: true, retryAfterSeconds: Math.max(1, Math.ceil(remainingMs / 1000)) };
    }
  } catch {
    // Circuit state is an optimization; never let it disable cached recall.
  }
  return { open: false, retryAfterSeconds: 0 };
}

async function writeGoogleNewsDecodeCircuit(env: AuthorResolveEnv | undefined, ttlMs = GOOGLE_NEWS_DECODE_TRANSIENT_TTL_MS): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  try {
    await bucket.put(
      GOOGLE_NEWS_DECODE_CIRCUIT_KEY,
      JSON.stringify({ blocked_until: new Date(Date.now() + ttlMs).toISOString() }),
      { httpMetadata: { contentType: "application/json; charset=utf-8" } }
    );
  } catch {
    // Circuit writes are best-effort; per-candidate negative caches still bound retries.
  }
}

async function writeGoogleNewsDecodeCache(
  key: string,
  decoded: { targetUrl: string | null; reason?: string },
  env?: AuthorResolveEnv
): Promise<void> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return;
  try {
    await bucket.put(
      key,
      JSON.stringify({ targetUrl: decoded.targetUrl || null, reason: decoded.reason || null, cachedAt: new Date().toISOString() }),
      { httpMetadata: { contentType: "application/json; charset=utf-8" } }
    );
  } catch {
    // Cache writes are best-effort; the decode result itself is still usable.
  }
}

interface GoogleNewsDecodeSlot {
  articleUrl: string;
  promise: Promise<GoogleNewsDecodeResult>;
  resolve: (result: GoogleNewsDecodeResult) => void;
  owned: boolean;
}

async function resolveAndCacheGoogleNewsArticleUrls(
  articleUrls: ReadonlyArray<string>,
  cacheKeys: ReadonlyArray<string>,
  env?: AuthorResolveEnv
): Promise<GoogleNewsDecodeResult[]> {
  const results: GoogleNewsDecodeResult[] = new Array(articleUrls.length);
  const paramsResults = await mapWithConcurrency(articleUrls, GOOGLE_NEWS_DECODE_CONCURRENCY, (articleUrl) =>
    fetchGoogleNewsDecodeParams(articleUrl)
  );
  const preparedRequests: Array<{ index: number; request: NonNullable<Awaited<ReturnType<typeof fetchGoogleNewsDecodeParams>>["prepared"]> }> = [];
  for (let index = 0; index < paramsResults.length; index += 1) {
    const paramsResult = paramsResults[index];
    if (paramsResult.prepared) {
      preparedRequests.push({ index, request: paramsResult.prepared });
      continue;
    }
    const failed = paramsResult.result || { targetUrl: null, reason: "google_news_missing_decoding_params" };
    results[index] = { ...failed, cacheHit: false };
    await writeGoogleNewsDecodeCache(cacheKeys[index], failed, env);
  }
  const decodedBatch = await decodeGoogleNewsTargetsBatch(
    preparedRequests.map((entry) => entry.request),
    articleUrls[0] || "https://news.google.com/"
  );
  for (let batchIndex = 0; batchIndex < preparedRequests.length; batchIndex += 1) {
    const entry = preparedRequests[batchIndex];
    const decoded = decodedBatch[batchIndex] || { targetUrl: null, reason: "google_news_decode_missing_target" };
    results[entry.index] = { ...decoded, cacheHit: false };
    await writeGoogleNewsDecodeCache(cacheKeys[entry.index], decoded, env);
  }
  if (
    results.some((result) =>
      /google_news_(?:wrapper|decode)_http_(?:429|5\d\d)/.test(result?.reason || "")
    )
  ) {
    await writeGoogleNewsDecodeCircuit(env);
  }
  return results;
}

async function settleGoogleNewsDecodeSlots(
  slots: ReadonlyArray<GoogleNewsDecodeSlot>,
  env: AuthorResolveEnv | undefined,
  budget: GoogleNewsDecodeBudget
): Promise<void> {
  const networkSlots: Array<{ slot: GoogleNewsDecodeSlot; cacheKey: string }> = [];
  try {
    const circuit = await readGoogleNewsDecodeCircuit(env);
    for (const slot of slots) {
      const cacheKey = await googleNewsDecodeCacheKey(slot.articleUrl);
      const cached = await readGoogleNewsDecodeCache(cacheKey, env);
      if (cached) {
        slot.resolve(cached);
        continue;
      }
      const directTarget = decodeGoogleNewsArticleUrlDirect(slot.articleUrl);
      if (directTarget) {
        const directResult = { targetUrl: directTarget, cacheHit: false };
        await writeGoogleNewsDecodeCache(cacheKey, directResult, env);
        slot.resolve(directResult);
        continue;
      }
      if (circuit.open) {
        slot.resolve({ targetUrl: null, reason: "google_news_decode_circuit_open", cacheHit: false });
        continue;
      }
      if (budget.remaining <= 0) {
        slot.resolve({ targetUrl: null, reason: "google_news_decode_budget_exhausted", cacheHit: false });
        continue;
      }
      budget.remaining -= 1;
      networkSlots.push({ slot, cacheKey });
    }
    if (networkSlots.length === 0) return;
    const decoded = await resolveAndCacheGoogleNewsArticleUrls(
      networkSlots.map((entry) => entry.slot.articleUrl),
      networkSlots.map((entry) => entry.cacheKey),
      env
    );
    for (let index = 0; index < networkSlots.length; index += 1) {
      networkSlots[index].slot.resolve(decoded[index] || { targetUrl: null, reason: "google_news_decode_error", cacheHit: false });
    }
  } catch {
    for (const slot of slots) {
      slot.resolve({ targetUrl: null, reason: "google_news_decode_error", cacheHit: false });
    }
  }
}

async function resolveGoogleNewsArticleUrlsCachedForAuthorRecall(
  articleUrls: ReadonlyArray<string>,
  env?: AuthorResolveEnv,
  budget?: GoogleNewsDecodeBudget
): Promise<GoogleNewsDecodeResult[]> {
  const effectiveBudget = budget || {
    remaining: articleUrls.length,
    inFlightByUrl: new Map<string, Promise<GoogleNewsDecodeResult>>(),
  };
  const slots: GoogleNewsDecodeSlot[] = [];
  const ownedSlots: GoogleNewsDecodeSlot[] = [];
  const seenOwned = new Set<string>();
  for (const articleUrl of articleUrls) {
    const existing = effectiveBudget.inFlightByUrl.get(articleUrl);
    if (existing) {
      slots.push({ articleUrl, promise: existing, resolve: () => {}, owned: false });
      continue;
    }
    let resolvePromise: (result: GoogleNewsDecodeResult) => void = () => {};
    const promise = new Promise<GoogleNewsDecodeResult>((resolve) => {
      resolvePromise = resolve;
    });
    effectiveBudget.inFlightByUrl.set(articleUrl, promise);
    const slot: GoogleNewsDecodeSlot = { articleUrl, promise, resolve: resolvePromise, owned: true };
    slots.push(slot);
    if (!seenOwned.has(articleUrl)) {
      seenOwned.add(articleUrl);
      ownedSlots.push(slot);
    }
  }
  const settlement = settleGoogleNewsDecodeSlots(ownedSlots, env, effectiveBudget);
  return Promise.all(
    slots.map((slot) => {
      if (!slot.owned) return slot.promise;
      return Promise.race([slot.promise, settlement.then(() => slot.promise)]);
    })
  );
}

export async function resolveGoogleNewsArticleUrlCachedForAuthorRecall(
  articleUrl: string,
  env?: AuthorResolveEnv
): Promise<GoogleNewsDecodeResult> {
  return (await resolveGoogleNewsArticleUrlsCachedForAuthorRecall([articleUrl], env))[0];
}

async function mapWithConcurrency<T, U>(
  items: ReadonlyArray<T>,
  concurrency: number,
  mapper: (item: T, index: number) => Promise<U>
): Promise<U[]> {
  const out: U[] = new Array(items.length);
  let nextIndex = 0;
  const workers = Array.from({ length: Math.max(1, Math.min(concurrency, items.length)) }, async () => {
    while (nextIndex < items.length) {
      const index = nextIndex;
      nextIndex += 1;
      out[index] = await mapper(items[index], index);
    }
  });
  await Promise.all(workers);
  return out;
}

async function fetchGoogleNewsRssArticlesDetailed(
  authorName: string,
  publisherDomain?: string | null,
  shouldDecodeWrapper?: (title: string) => boolean,
  queryModifier?: string | null,
  maxEntries: number = 60,
  env?: AuthorResolveEnv,
  decodeBudget?: GoogleNewsDecodeBudget
): Promise<{ articles: ResolvedAuthorArticle[]; incomplete: boolean }> {
  const trimmed = authorName.trim();
  if (!trimmed || trimmed.includes(".") || trimmed.split(/\s+/).length < 2) {
    return { articles: [], incomplete: false };
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXTERNAL_CHECK_TIMEOUT_MS);
  try {
    const cleanPublisherDomain = (publisherDomain || "").trim().toLowerCase().replace(/^www\./, "");
    const baseQuery = `"${trimmed}"${queryModifier ? ` ${queryModifier}` : ""}`;
    const query = cleanPublisherDomain ? `${baseQuery} site:${cleanPublisherDomain}` : baseQuery;
    const rssUrl = `https://news.google.com/rss/search?q=${encodeURIComponent(query)}&hl=en-US&gl=US&ceid=US:en`;
    const resp = await fetch(rssUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.1",
      },
    });
    let feedTransportIncomplete = false;
    let parsedFeed: ReturnType<typeof parseCanonicalFeed> = null;
    if (!resp.ok) {
      feedTransportIncomplete = true;
      await resp.body?.cancel().catch(() => {});
    } else {
      const xml = (await resp.text()).slice(0, 500_000);
      parsedFeed = parseCanonicalFeed(xml, rssUrl, { maxEntries: 60 });
      if (!parsedFeed) feedTransportIncomplete = true;
    }
    const items: ResolvedAuthorArticle[] = [];
    const maxEntryCount = Math.max(1, Math.min(60, maxEntries));
    const currentEntries = (parsedFeed?.entries || []).slice(0, maxEntryCount);
    const ledgerPreparation = await prepareGoogleNewsCandidateEntries(trimmed, currentEntries, maxEntryCount, env);
    const entries = ledgerPreparation.entries.filter(
      (entry) => !isBookReviewAboutAuthor(entry.title || "", trimmed)
    );
    const decodeInputs: Array<{ index: number; articleUrl: string }> = [];
    const decodedTargets: Array<GoogleNewsDecodeResult | undefined> = entries.map((entry, index) => {
      if (!isGoogleNewsArticleUrl(entry.url)) return { targetUrl: null };
      const titleForDecision = entry.title || "";
      if (
        (shouldDecodeWrapper && !shouldDecodeWrapper(titleForDecision)) ||
        isBookReviewAboutAuthor(titleForDecision, trimmed)
      ) {
        return { targetUrl: null, reason: "google_news_decode_not_requested" };
      }
      decodeInputs.push({ index, articleUrl: entry.url });
      return undefined;
    });
    const decodedBatch = await resolveGoogleNewsArticleUrlsCachedForAuthorRecall(
      decodeInputs.map((input) => input.articleUrl),
      env,
      decodeBudget
    );
    for (let batchIndex = 0; batchIndex < decodeInputs.length; batchIndex += 1) {
      decodedTargets[decodeInputs[batchIndex].index] = decodedBatch[batchIndex];
    }
    for (let index = 0; index < entries.length; index += 1) {
      const entry = entries[index];
      let title = entry.title;
      const sourceName = entry.source_name && entry.source_name !== parsedFeed?.title ? entry.source_name : null;
      if (sourceName && title.endsWith(` - ${sourceName}`)) {
        title = title.slice(0, -(sourceName.length + 3)).trim();
      }
      if (!title || !entry.url.startsWith("http")) continue;
      const resolvedTarget = decodedTargets[index]?.targetUrl || null;
      const decodeReason = decodedTargets[index]?.reason || null;
      const canonicalUrl = resolvedTarget || entry.url;
      const publisherSourceUrl = entry.source_url || null;
      items.push({
        title,
        url: canonicalUrl,
        published_at: entry.published_at,
        summary: null,
        source_domain: extractArticleOwnDomain(publisherSourceUrl || canonicalUrl, ""),
        source_name: sourceName,
        evidence_url: entry.url,
        evidence_source_url: publisherSourceUrl,
        ...(decodeReason && !resolvedTarget && isGoogleNewsArticleUrl(entry.url)
          ? { google_news_decode_failed: true, google_news_decode_reason: decodeReason }
          : {}),
      });
    }
    await finalizeGoogleNewsCandidateLedgerDecode(ledgerPreparation.ledgerKey, entries, decodedTargets, env);
    return {
      articles: items,
      incomplete:
        feedTransportIncomplete ||
        items.some(
          (item) =>
            item.google_news_decode_failed === true &&
            item.google_news_decode_reason !== "google_news_decode_not_requested"
        ),
    };
  } catch {
    return { articles: [], incomplete: true };
  } finally {
    clearTimeout(timer);
  }
}


export async function fetchGoogleNewsRssArticles(
  authorName: string,
  publisherDomain?: string | null,
  shouldDecodeWrapper?: (title: string) => boolean,
  queryModifier?: string | null,
  maxEntries: number = 60,
  env?: AuthorResolveEnv,
  decodeBudget?: GoogleNewsDecodeBudget
): Promise<ResolvedAuthorArticle[]> {
  return (await fetchGoogleNewsRssArticlesDetailed(
    authorName,
    publisherDomain,
    shouldDecodeWrapper,
    queryModifier,
    maxEntries,
    env,
    decodeBudget
  )).articles;
}
interface WikimediaLicenseInfo {
  license: AvatarLicense;
  attribution: string | null;
}

interface ResolvedWikipediaPortrait {
  avatarUrl: string;
  displayName: string | null;
  pageUrl: string | null;
  bio: string | null;
  license: AvatarLicense;
  attribution: string | null;
}

function extractWikimediaFileName(imageUrl: string): string | null {
  try {
    const parsed = new URL(imageUrl);
    const host = parsed.hostname.toLowerCase();
    if (host !== "wikimedia.org" && !host.endsWith(".wikimedia.org")) return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    const thumbIdx = segments.indexOf("thumb");
    if (thumbIdx >= 0 && segments.length > thumbIdx + 3) {
      return `File:${decodeURIComponent(segments[thumbIdx + 3])}`;
    }
    const last = segments[segments.length - 1];
    if (last && /\.[a-z0-9]{2,5}$/i.test(last)) {
      return `File:${decodeURIComponent(last)}`;
    }
    return null;
  } catch {
    return null;
  }
}

function classifyWikimediaLicense(rawShortName: string): AvatarLicense {
  const lower = rawShortName.toLowerCase();
  if (lower.includes("cc0")) return "cc0";
  if (lower.includes("public domain") || lower === "pd" || lower.startsWith("pd-")) {
    return "public_domain";
  }
  if (lower.includes("cc by-sa") || lower.includes("cc-by-sa")) return "cc_by_sa";
  if (lower.includes("cc by") || lower.includes("cc-by")) return "cc_by";
  return "unknown";
}

async function fetchWikimediaAttribution(imageUrl: string): Promise<WikimediaLicenseInfo> {
  const fileTitle = extractWikimediaFileName(imageUrl);
  if (!fileTitle) return { license: "unknown", attribution: "Wikipedia" };

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXTERNAL_CHECK_TIMEOUT_MS);
  try {
    const apiUrl =
      `https://commons.wikimedia.org/w/api.php?action=query&titles=${encodeURIComponent(fileTitle)}` +
      `&prop=imageinfo&iiprop=extmetadata&format=json`;
    const resp = await fetch(apiUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) {
      return { license: "cc_by_sa", attribution: `Wikimedia Commons (${fileTitle})` };
    }
    const data = (await resp.json()) as {
      query?: {
        pages?: Record<
          string,
          {
            imageinfo?: Array<{
              extmetadata?: {
                LicenseShortName?: { value?: string };
                Artist?: { value?: string };
              };
            }>;
          }
        >;
      };
    };
    const pages = data.query?.pages;
    const firstPage = pages ? Object.values(pages)[0] : undefined;
    const meta = firstPage?.imageinfo?.[0]?.extmetadata;
    const licenseShort = stripTagsAndClean(meta?.LicenseShortName?.value || "");
    const artist = stripTagsAndClean(meta?.Artist?.value || "");
    const license = licenseShort ? classifyWikimediaLicense(licenseShort) : "cc_by_sa";

    const parts: string[] = [];
    if (artist) parts.push(`Photo by ${artist.slice(0, 120)}`);
    if (licenseShort) parts.push(licenseShort);
    parts.push("via Wikimedia Commons");

    return { license, attribution: parts.join(" · ") };
  } catch {
    return { license: "cc_by_sa", attribution: `Wikimedia Commons (${fileTitle})` };
  } finally {
    clearTimeout(timer);
  }
}

async function resolveWikipediaPortrait(
  nameCandidates: string[]
): Promise<{
  result: ResolvedWikipediaPortrait | null;
  disambiguationCandidates: string[];
}> {
  const uniqueNames = Array.from(
    new Set(
      nameCandidates
        .map((n) => n.trim())
        .filter((n) => n.length >= 4 && !n.includes(".") && n.split(/\s+/).length >= 2)
    )
  ).slice(0, 4);
  const disambiguationCandidates: string[] = [];

  for (const name of uniqueNames) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), EXTERNAL_CHECK_TIMEOUT_MS);
    try {
      const slug = encodeURIComponent(name.replace(/\s+/g, "_"));
      const resp = await fetch(`https://en.wikipedia.org/api/rest_v1/page/summary/${slug}`, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
      });
      if (!resp.ok) continue;
      const data = (await resp.json()) as {
        type?: string;
        title?: string;
        description?: string;
        extract?: string;
        thumbnail?: { source?: string };
        originalimage?: { source?: string };
        content_urls?: { desktop?: { page?: string } };
      };
      if (data.type === "disambiguation") {
        disambiguationCandidates.push(name);
        continue;
      }
      if (data.type !== "standard") continue;
      const imageUrl = data.thumbnail?.source || data.originalimage?.source;
      if (!imageUrl || !imageUrl.startsWith("http")) continue;
      const combined = `${data.description || ""} ${(data.extract || "").slice(0, 300)}`.toLowerCase();
      if (!WIKIPEDIA_PERSON_KEYWORDS.some((kw) => combined.includes(kw))) continue;

      const wmInfo = await fetchWikimediaAttribution(imageUrl);
      const pageUrl = data.content_urls?.desktop?.page || `https://en.wikipedia.org/wiki/${slug}`;
      const bio = cleanBioText(data.description || data.extract || null);

      return {
        result: {
          avatarUrl: imageUrl,
          displayName: (data.title || "").trim() || null,
          pageUrl,
          bio,
          license: wmInfo.license,
          attribution: wmInfo.attribution,
        },
        disambiguationCandidates,
      };
    } catch {
      // Ignore Wikipedia lookup failures
    } finally {
      clearTimeout(timer);
    }
  }
  return { result: null, disambiguationCandidates };
}

export function namesConflict(a: string, b: string): boolean {
  const normA = a.toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  const normB = b.toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  if (!normA || !normB) return false;
  if (normA === normB || normA.includes(normB) || normB.includes(normA)) return false;
  const tokensA = new Set(normA.split(/\s+/).filter((t) => t.length >= 2));
  const tokensB = new Set(normB.split(/\s+/).filter((t) => t.length >= 2));
  for (const t of tokensA) {
    if (tokensB.has(t)) return false;
  }
  return true;
}

function inferDefaultAvatarLicense(source: AuthorAvatarSource): AvatarLicense | null {
  switch (source) {
    case "json_ld_author_image":
    case "html_avatar_img":
    case "og_image":
    case "apple_touch_icon":
    case "rsshub_feed":
    case "native_rss_feed":
    case "firecrawl_scrape":
    case "firecrawl_search":
      return "first_party";
    case "rel_me_github":
    case "json_ld_sameas_github":
    case "rel_me_mastodon":
    case "rel_me_x":
    case "json_ld_sameas_x":
    case "twitter_creator":
    case "github_profile_link":
    case "twitter_profile_link":
    case "unavatar_domain":
    case "fxtwitter_profile":
      return "platform_profile";
    case "wikipedia_portrait":
      return "cc_by_sa";
    case "multi_author_publication":
    case "none":
      return null;
  }
}

// ============================================================================
// X / Twitter Author Helpers (Preserved Exports + Zero Exa)
// ============================================================================

export function isXHost(domain: string): boolean {
  const clean = domain.trim().toLowerCase().replace(/^www\./, "");
  return (
    clean === "x.com" ||
    clean.endsWith(".x.com") ||
    clean === "twitter.com" ||
    clean.endsWith(".twitter.com")
  );
}

interface FxTwitterUser {
  screenName: string;
  name: string | null;
  description: string | null;
  avatarUrl: string | null;
  websiteUrl: string | null;
  numericUserId: string | null;
}

interface FxTwitterArticleObject {
  id?: string;
  title?: string;
  preview_text?: string;
  cover_media?: { media_info?: { original_img_url?: string } };
}

interface FxTwitterStatusObject {
  type?: string;
  url?: string;
  id?: string;
  text?: string;
  created_at?: string;
  created_timestamp?: number;
  is_note_tweet?: boolean;
  author?: {
    name?: string;
    screen_name?: string;
    avatar_url?: string;
  };
  raw_text?: {
    text?: string;
    facets?: Array<{ type?: string; replacement?: string }>;
  };
  card?: { url?: string };
  article?: FxTwitterArticleObject;
  media?: { photos?: Array<{ url?: string }> };
}

interface FxTwitterProfileArticlesPage {
  code?: number;
  results?: FxTwitterStatusObject[];
  cursor?: { top?: string; bottom?: string };
}

function upgradeTwitterAvatarUrl(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed.startsWith("http://") && !trimmed.startsWith("https://")) return null;
  if (trimmed.includes("pbs.twimg.com/profile_images/")) {
    return trimmed.replace(/_normal(\.[a-z0-9]+)(\?.*)?$/i, "_400x400$1$2");
  }
  return trimmed;
}

async function fetchFxTwitterUser(handle: string): Promise<FxTwitterUser | null> {
  const cleanHandle = normalizeTwitterHandle(handle);
  if (!cleanHandle) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 4_000);
  try {
    const resp = await fetch(`https://api.fxtwitter.com/${encodeURIComponent(cleanHandle)}`, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) return null;
    const data = (await resp.json()) as {
      code?: number;
      user?: {
        id?: string | number;
        screen_name?: string;
        name?: string;
        description?: string;
        avatar_url?: string;
        website?: { url?: string | null } | null;
      };
    };
    if (data.code !== 200 || !data.user) return null;
    const websiteRaw = data.user.website?.url?.trim() || null;
    const websiteUrl =
      websiteRaw && (websiteRaw.startsWith("http://") || websiteRaw.startsWith("https://"))
        ? websiteRaw
        : null;
    return {
      screenName: normalizeTwitterHandle(data.user.screen_name) || cleanHandle,
      name: data.user.name?.trim() || null,
      description: data.user.description?.trim() || null,
      avatarUrl: upgradeTwitterAvatarUrl(data.user.avatar_url),
      websiteUrl,
      numericUserId: data.user.id !== undefined && data.user.id !== null ? String(data.user.id) : null,
    };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

export function extractXHandleFromAnyUrl(rawUrl: string): string | null {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length === 0) return null;
    return normalizeTwitterHandle(segments[0]);
  } catch {
    return null;
  }
}

function canonicalXArticleUrl(handle: string, sourcePostId: string): string {
  return `https://x.com/${handle}/article/${sourcePostId}`;
}

function resolveFxTwitterArticleStatus(
  status: FxTwitterStatusObject | null | undefined,
  expectedHandle: string | null,
  displayName?: string | null
): ResolvedAuthorArticle | null {
  if (!status || status.is_note_tweet === true) return null;
  const authorHandle = normalizeTwitterHandle(status.author?.screen_name || "");
  if (!authorHandle) return null;
  if (expectedHandle && authorHandle.toLowerCase() !== expectedHandle.toLowerCase()) return null;
  const sourcePostId = typeof status.id === "string" && /^\d{10,25}$/.test(status.id) ? status.id : null;
  const articleEntityId =
    typeof status.article?.id === "string" && /^\d{10,25}$/.test(status.article.id) ? status.article.id : null;
  const title = status.article?.title?.trim() || "";
  if (!sourcePostId || !articleEntityId || !title) return null;
  const createdAtMs = status.created_at
    ? Date.parse(status.created_at)
    : typeof status.created_timestamp === "number"
      ? status.created_timestamp * 1000
      : NaN;
  return {
    title,
    url: canonicalXArticleUrl(authorHandle, sourcePostId),
    published_at: Number.isFinite(createdAtMs) ? new Date(createdAtMs).toISOString() : null,
    summary: cleanBioText(status.article?.preview_text || null),
    cover_image_url:
      status.article?.cover_media?.media_info?.original_img_url || status.media?.photos?.[0]?.url || null,
    reading_time_minutes: null,
    source_domain: "x.com",
    source_name: status.author?.name?.trim() || displayName || `@${authorHandle}`,
    evidence_source_url: `https://x.com/${authorHandle}`,
    content_kind: "x_article",
    audio_url: null,
    x_article_verified: true,
    x_article_id: articleEntityId,
    x_source_post_id: sourcePostId,
  };
}


function hasVerifiedXArticleEvidence(article: { x_article_verified?: boolean; x_article_id?: string }): boolean {
  return article.x_article_verified === true && typeof article.x_article_id === "string" && article.x_article_id.length > 0;
}

export function isArticleStrictlyForXAuthor(
  articleUrl: string,
  articleTitle: string,
  articleAuthor: string | null | undefined,
  targetHandle: string | null,
  targetDisplayName: string,
  personalDomain: string | null,
  xArticleVerified = false
): boolean {
  let host = "";
  let pathname = "";
  try {
    const parsed = new URL(articleUrl);
    host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    pathname = parsed.pathname.toLowerCase();
  } catch {
    return false;
  }

  if (isXHost(host)) {
    const urlHandle = extractXHandleFromAnyUrl(articleUrl);
    if (!targetHandle || !urlHandle || urlHandle.toLowerCase() !== targetHandle.toLowerCase()) {
      return false;
    }
    return xArticleVerified && (/\/status\//.test(pathname) || /\/article\//.test(pathname));
  }

  if (personalDomain && (host === personalDomain || host.endsWith(`.${personalDomain}`))) {
    return pathname.length > 1 && pathname !== "/";
  }

  const lowerName = targetDisplayName.trim().toLowerCase();
  const lowerHandle = targetHandle?.trim().toLowerCase() || "";
  const lowerAuthor = (articleAuthor || "").trim().toLowerCase();
  const lowerTitle = articleTitle.trim().toLowerCase();

  if (lowerName && lowerAuthor && (lowerAuthor === lowerName || lowerAuthor.includes(lowerName))) {
    return true;
  }
  if (lowerHandle && (pathname.includes(`/${lowerHandle}`) || pathname.includes(`/@${lowerHandle}`))) {
    return true;
  }
  if (lowerName && lowerName.split(/\s+/).length >= 2 && lowerTitle.includes(lowerName)) {
    return true;
  }
  return false;
}

async function fetchFxTwitterStatusById(
  sourcePostId: string,
  expectedHandle: string | null,
  displayName?: string | null
): Promise<ResolvedAuthorArticle | null> {
  if (!/^\d{10,25}$/.test(sourcePostId)) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 3_500);
  try {
    const resp = await fetch(`https://api.fxtwitter.com/2/status/${sourcePostId}`, {
      method: "GET",
      signal: controller.signal,
      headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
    });
    if (!resp.ok) return null;
    const data = (await resp.json()) as { code?: number; status?: FxTwitterStatusObject };
    if (data.code !== 200 || !data.status) return null;
    return resolveFxTwitterArticleStatus(data.status, expectedHandle, displayName);
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function fetchPublicXExternalLinkCandidates(
  handle: string,
  maxPages = 4,
  maxCandidates = 16
): Promise<Array<{ url: string; provenanceUrl: string; ownPost: boolean }>> {
  const cleanHandle = normalizeTwitterHandle(handle);
  if (!cleanHandle) return [];
  const candidates = new Map<string, { url: string; provenanceUrl: string; ownPost: boolean }>();
  let cursor: string | null = null;
  const seenCursors = new Set<string>();

  for (let page = 0; page < maxPages && candidates.size < maxCandidates; page += 1) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 4_000);
    try {
      const endpoint = `https://api.fxtwitter.com/2/profile/${encodeURIComponent(cleanHandle)}/statuses`;
      const url = new URL(endpoint);
      if (cursor) url.searchParams.set("cursor", cursor);
      const resp = await fetch(url.toString(), {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
      });
      if (!resp.ok) break;
      const data = (await resp.json()) as FxTwitterProfileArticlesPage;
      if (data.code !== 200 || !Array.isArray(data.results)) break;

      for (const status of data.results) {
        const statusHandle = normalizeTwitterHandle(status.author?.screen_name || "");
        const ownPost = Boolean(statusHandle && statusHandle.toLowerCase() === cleanHandle.toLowerCase());
        const externalUrls = new Set<string>();
        for (const facet of status.raw_text?.facets || []) {
          if (facet.type === "url" && facet.replacement) externalUrls.add(facet.replacement);
        }
        if (status.card?.url) externalUrls.add(status.card.url);
        for (const rawExternalUrl of externalUrls) {
          const safe = validateSafePublicHttpUrl(rawExternalUrl);
          if (!safe.ok) continue;
          const normalizedUrl = safe.url.toString();
          const host = normalizeRegistryDomain(normalizedUrl);
          if (!host || isXHost(host) || host === "t.co") continue;
          const key = canonicalArticleMatchKey(normalizedUrl);
          const existing = candidates.get(key);
          if (!existing || (!existing.ownPost && ownPost)) {
            candidates.set(key, {
              url: normalizedUrl,
              provenanceUrl: status.url || endpoint,
              ownPost,
            });
          }
        }
      }

      const nextCursor = typeof data.cursor?.bottom === "string" && data.cursor.bottom.trim() ? data.cursor.bottom : null;
      if (!nextCursor || seenCursors.has(nextCursor)) break;
      seenCursors.add(nextCursor);
      cursor = nextCursor;
    } catch {
      break;
    } finally {
      clearTimeout(timer);
    }
  }

  return Array.from(candidates.values())
    .sort((a, b) => Number(b.ownPost) - Number(a.ownPost))
    .slice(0, maxCandidates);
}

export async function fetchPublicXAuthorArticles(
  handle: string,
  displayName?: string | null,
  deadlineMs?: number | null
): Promise<{ articles: ResolvedAuthorArticle[]; avatarUrl: string | null; enumerationComplete: boolean }> {
  const cleanHandle = normalizeTwitterHandle(handle);
  if (!cleanHandle) return { articles: [], avatarUrl: null, enumerationComplete: false };
  const xWalkDeadlineMs = typeof deadlineMs === "number" ? deadlineMs : null;

  const statuses: FxTwitterStatusObject[] = [];
  const provenanceBySourcePostId = new Map<string, { endpoint: string; requestUrl: string; cursor: string | null }>();
  const seenArticleEntityIds = new Set<string>();
  const seenCursors = new Set<string>();
  let cursor: string | null = null;
  let avatarUrl: string | null = null;
  let observedTerminalPage = false;
  let transportIncomplete = false;
  const transientRetriesByCursor = new Map<string, number>();
  const shouldRetryTransientPage = (): boolean => {
    const retryKey = cursor || "__initial__";
    const retries = transientRetriesByCursor.get(retryKey) || 0;
    if (retries >= 2) return false;
    transientRetriesByCursor.set(retryKey, retries + 1);
    return true;
  };

  for (let page = 0; page < 6 && statuses.length < MAX_RESOLVED_ARTICLES; page += 1) {
    // Wall-clock deadline: an unfinished enumeration must not claim completeness; the
    // truncated cursor flows into the continuation ledger exactly like the page cap.
    if (xWalkDeadlineMs !== null && Date.now() >= xWalkDeadlineMs) break;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 4_500);
    try {
      const endpoint = `https://api.fxtwitter.com/2/profile/${encodeURIComponent(cleanHandle)}/articles`;
      const url = new URL(endpoint);
      if (cursor) url.searchParams.set("cursor", cursor);
      const requestUrl = url.toString();
      const requestCursor = cursor;
      const resp = await fetch(requestUrl, {
        method: "GET",
        redirect: "follow",
        signal: controller.signal,
        headers: { "User-Agent": USER_AGENT, Accept: "application/json" },
      });
      if (!resp.ok) {
        if (shouldRetryTransientPage()) {
          page = -1;
          continue;
        }
        transportIncomplete = true;
        break;
      }
      const data = (await resp.json()) as FxTwitterProfileArticlesPage;
      if (data.code !== 200 || !Array.isArray(data.results)) {
        if (shouldRetryTransientPage()) {
          page = -1;
          continue;
        }
        transportIncomplete = true;
        break;
      }
      const nextCursor = typeof data.cursor?.bottom === "string" && data.cursor.bottom.trim() ? data.cursor.bottom : null;
      if (data.results.length === 0) {
        if (!nextCursor) {
          observedTerminalPage = true;
          break;
        }
        if (seenCursors.has(nextCursor)) {
          transportIncomplete = true;
          break;
        }
        seenCursors.add(nextCursor);
        cursor = nextCursor;
        continue;
      }

      for (const status of data.results) {
        const authorHandle = normalizeTwitterHandle(status.author?.screen_name || "");
        if (!authorHandle || authorHandle.toLowerCase() !== cleanHandle.toLowerCase()) continue;
        if (!avatarUrl) avatarUrl = upgradeTwitterAvatarUrl(status.author?.avatar_url);
        const articleEntityId = typeof status.article?.id === "string" ? status.article.id : "";
        if (!/^\d{10,25}$/.test(articleEntityId) || seenArticleEntityIds.has(articleEntityId)) continue;
        seenArticleEntityIds.add(articleEntityId);
        statuses.push(status);
        if (status.id) {
          provenanceBySourcePostId.set(status.id, { endpoint, requestUrl, cursor: requestCursor });
        }
        if (statuses.length >= MAX_RESOLVED_ARTICLES) break;
      }

      if (!nextCursor) {
        observedTerminalPage = true;
        break;
      }
      if (seenCursors.has(nextCursor)) {
        transportIncomplete = true;
        break;
      }
      seenCursors.add(nextCursor);
      cursor = nextCursor;
    } catch {
      if (shouldRetryTransientPage()) {
        page = -1;
        continue;
      }
      transportIncomplete = true;
      break;
    } finally {
      clearTimeout(timer);
    }
  }

  const hydrated: ResolvedAuthorArticle[] = [];
  const concurrency = 6;
  for (let i = 0; i < statuses.length; i += concurrency) {
    const wave = statuses.slice(i, i + concurrency);
    const resolved = await Promise.all(
      wave.map(async (status) => {
        if (!status.id) return null;
        let article = await fetchFxTwitterStatusById(status.id, cleanHandle, displayName);
        if (!article) {
          article = await fetchFxTwitterStatusById(status.id, cleanHandle, displayName);
        }
        // Enumeration already carries positive structured `article` evidence. Hydration can
        // improve metadata, but a transient status-endpoint failure must not silently drop a
        // verified X Article or make cold-start recall nondeterministic.
        if (!article) {
          article = resolveFxTwitterArticleStatus(status, cleanHandle, displayName);
        }
        const provenance = provenanceBySourcePostId.get(status.id);
        if (article && provenance) {
          article.x_discovery_endpoint = provenance.endpoint;
          if (provenance.cursor) article.x_discovery_cursor = provenance.cursor;
          if (!article.evidence_url) article.evidence_url = provenance.requestUrl;
        }
        return article;
      })
    );
    for (const article of resolved) {
      if (article) hydrated.push(article);
    }
  }
  const enumerationComplete = observedTerminalPage && !transportIncomplete && statuses.length < MAX_RESOLVED_ARTICLES;
  return { articles: hydrated, avatarUrl, enumerationComplete };
}

async function fetchFxTwitterStatusArticle(
  rawArticleUrl: string | null,
  expectedHandle: string | null
): Promise<ResolvedAuthorArticle | null> {
  if (!rawArticleUrl) return null;
  try {
    const parsed = new URL(rawArticleUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const m = /^\/([A-Za-z0-9_]{1,15})\/(?:status|article)\/(\d{10,25})/i.exec(parsed.pathname);
    if (!m) return null;
    const urlHandle = normalizeTwitterHandle(m[1]);
    const sourcePostId = m[2];
    if (!urlHandle || (expectedHandle && urlHandle.toLowerCase() !== expectedHandle.toLowerCase())) return null;
    return fetchFxTwitterStatusById(sourcePostId, expectedHandle || urlHandle);
  } catch {
    return null;
  }
}

export async function verifyXArticleCandidates(
  candidates: ReadonlyArray<ResolvedAuthorArticle>,
  expectedHandle: string | null,
  maxCandidates = 12
): Promise<ResolvedAuthorArticle[]> {
  const seen = new Set<string>();
  const candidatesToVerify: ResolvedAuthorArticle[] = [];
  for (const candidate of candidates) {
    const canonical = canonicalizeArticleUrlForDedup(candidate.url) || candidate.url;
    const key = canonical.toLowerCase().replace(/\/+$/, "");
    if (!key || seen.has(key)) continue;
    seen.add(key);
    candidatesToVerify.push(candidate);
    if (candidatesToVerify.length >= maxCandidates) break;
  }
  const verified = await Promise.all(
    candidatesToVerify.map(async (candidate) => {
      const article = await fetchFxTwitterStatusArticle(candidate.url, expectedHandle);
      if (!article) return null;
      article.evidence_url = candidate.evidence_url || article.evidence_url || null;
      article.evidence_source_url = candidate.evidence_source_url || article.evidence_source_url || null;
      return article;
    })
  );
  return verified.filter((item): item is ResolvedAuthorArticle => Boolean(item));
}

async function verifyMixedXWorkItems(
  items: ReadonlyArray<ResolvedAuthorArticle>,
  expectedHandle: string | null,
  maxXCandidates = 12
): Promise<ResolvedAuthorArticle[]> {
  const output: ResolvedAuthorArticle[] = [];
  const xCandidates: ResolvedAuthorArticle[] = [];
  const normalizedExpectedHandle = expectedHandle?.trim().toLowerCase() || "";
  for (const item of items) {
    const host = normalizeDomain(null, item.url);
    const kind = normalizeAuthorContentKind(item.content_kind, {
      url: item.url,
      title: item.title,
      audioUrl: item.audio_url,
    });
    const isXWork = Boolean(host && isXHost(host) && kind === "x_article");
    if (!isXWork) {
      output.push(item);
      continue;
    }

    // An X work must carry positive identity evidence. Without the author's verified handle,
    // even a long-form-looking X URL is not attributable enough to enter a bibliography.
    const urlHandle = extractXHandleFromAnyUrl(item.url);
    if (!normalizedExpectedHandle || !urlHandle || urlHandle.toLowerCase() !== normalizedExpectedHandle) {
      continue;
    }
    if (hasVerifiedXArticleEvidence(item)) {
      output.push(item);
    } else {
      xCandidates.push(item);
    }
  }
  const verified = await verifyXArticleCandidates(xCandidates, expectedHandle, maxXCandidates);
  return [...output, ...verified];
}

async function verifySeedXArticleUrls(
  seedArticleUrls: ReadonlyArray<string> | null | undefined,
  maxCandidatesPerHandle = 5
): Promise<ResolvedAuthorArticle[]> {
  const seedXArticlesByHandle = new Map<string, ResolvedAuthorArticle[]>();
  for (const rawSeedArticleUrl of seedArticleUrls || []) {
    const seedArticleUrl = String(rawSeedArticleUrl || "").trim();
    const seedHandle = extractXHandleFromAnyUrl(seedArticleUrl);
    if (!seedHandle) continue;
    const list = seedXArticlesByHandle.get(seedHandle.toLowerCase()) || [];
    list.push({
      title: seedArticleUrl,
      url: seedArticleUrl,
      content_kind: "x_article",
    });
    seedXArticlesByHandle.set(seedHandle.toLowerCase(), list);
  }
  const verified: ResolvedAuthorArticle[] = [];
  for (const [seedHandle, seedCandidates] of seedXArticlesByHandle) {
    verified.push(...await verifyXArticleCandidates(seedCandidates, seedHandle, maxCandidatesPerHandle));
  }
  return verified;
}

function isUnverifiedXWork(article: RegistryAuthorArticle): boolean {
  const host = normalizeDomain(null, article.url);
  if (!host || !isXHost(host)) return false;
  const kind = normalizeAuthorContentKind(article.content_kind, {
    url: article.url,
    title: article.title,
    audioUrl: article.audio_url,
  });
  return kind === "x_article" && !hasVerifiedXArticleEvidence(article);
}

async function fetchR2CatalogArticlesForAuthor(
  env: AuthorResolveEnv | undefined,
  query: { xHandle?: string | null; authorName?: string | null; domain?: string | null }
): Promise<ResolvedAuthorArticle[]> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return [];
  try {
    const obj = await bucket.get("discover/catalog_v1.json");
    if (!obj) return [];
    const snap = (await obj.json()) as {
      items?: Array<{
        canonical_url?: string;
        title?: string;
        summary?: string;
        author_name?: string;
        source_name?: string;
        source_domain?: string;
        cover_image_url?: string | null;
        published_at?: string | null;
        reading_time_minutes?: number | null;
        content_kind?: string | null;
        audio_url?: string | null;
      }>;
    };
    const items = Array.isArray(snap?.items) ? snap.items : [];
    const lowerHandle = query.xHandle?.trim().toLowerCase() || "";
    const lowerAuthor =
      query.authorName?.trim().toLowerCase().replace(/^@+/, "").replace(/\s+/g, " ") || "";

    const matched: ResolvedAuthorArticle[] = [];
    for (const item of items) {
      const url = (item.canonical_url || "").trim();
      const title = (item.title || "").trim();
      if (!url || !title) continue;

      let isMatch = false;
      if (lowerHandle) {
        const urlHandle = extractXHandleFromAnyUrl(url);
        const itemAuthorClean = (item.author_name || "").trim().toLowerCase().replace(/^@+/, "");
        if (urlHandle?.toLowerCase() === lowerHandle || itemAuthorClean === lowerHandle) {
          isMatch = true;
        }
      }
      if (!isMatch && lowerAuthor && lowerAuthor.length >= 3) {
        const itemAuthorNorm = (item.author_name || "").trim().toLowerCase().replace(/\s+/g, " ");
        if (itemAuthorNorm === lowerAuthor) {
          isMatch = true;
        }
      }
      if (!isMatch) continue;

      matched.push(
        normalizeRegistryArticle({
          title,
          url,
          published_at: item.published_at ?? null,
          summary: item.summary ? cleanBioText(item.summary) : null,
          cover_image_url: item.cover_image_url ?? null,
          reading_time_minutes: item.reading_time_minutes ?? null,
          source_domain: extractArticleOwnDomain(url, item.source_domain),
          source_name: item.source_name || item.source_domain || query.authorName || null,
          content_kind: normalizeAuthorContentKind(item.content_kind, {
            url,
            title,
            audioUrl: item.audio_url,
          }),
          audio_url: item.audio_url ?? null,
        })
      );
      if (matched.length >= MAX_RESOLVED_ARTICLES) break;
    }
    return matched;
  } catch {
    return [];
  }
}

// ============================================================================
// Signal-Driven Multi-Author Publication Classifier (ZERO Hardcoded Lists!)
// ============================================================================

function hasNaturalPersonNameShape(authorName: string): boolean {
  const clean = authorName.trim();
  const tokens = clean.split(/\s+/).filter(Boolean);
  if (tokens.length < 2 || tokens.length > 5) return false;
  const functionWords = new Set(["a", "an", "and", "at", "by", "for", "from", "in", "of", "on", "the", "to", "with"]);
  const titleLikeWords = new Set(["after", "before", "blog", "coding", "daily", "digital", "letters", "life", "notes", "online", "software", "tech", "weekly", "world"]);
  return tokens.every((token) => {
    const normalized = token.toLowerCase().replace(/[^a-z0-9]/g, "");
    if (!normalized || functionWords.has(normalized) || titleLikeWords.has(normalized)) return false;
    return /^[\p{L}][\p{L}.'’-]*$/u.test(token);
  });
}

/**
 * Multi-author publisher input may reject obvious brands/organizations before author work begins.
 * A person's own eponymous domain is positive identity evidence, not publication evidence: domain
 * overlap alone must not silently drop writers such as "Troy Hunt" at troyhunt.com.
 */
export function shouldRejectPublicationAuthorName(authorName: string, domain: string): boolean {
  const clean = authorName.trim().toLowerCase();
  if (!clean) return true;
  if (/^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/.test(clean)) return true;
  const tokens = clean.split(/\s+/).filter(Boolean);
  if (tokens.length < 2) return true;
  if (/\b(staff|editorial|editors|newsroom|desk|magazine|times|post|journal|review|press|media|news|podcast|radio|network)\b/i.test(clean)) return true;
  const domainCore = domain.toLowerCase().replace(/^www\./, "").split(".")[0] || "";
  const compactAuthor = clean.replace(/^the\s+/i, "").replace(/[^a-z0-9]/g, "");
  const overlapsDomain = Boolean(
    domainCore.length >= 3 &&
      (compactAuthor === domainCore || compactAuthor.includes(domainCore) || domainCore.includes(compactAuthor))
  );
  return overlapsDomain && !hasNaturalPersonNameShape(authorName);
}

export function looksLikePublicationName(authorName: string, domain: string): boolean {
  const clean = authorName.trim().toLowerCase();
  if (!clean) return true;
  // Dots are valid in personal names with initials (for example "Pedro L. Gonzalez").
  // Only a compact domain-shaped token is publication/platform-like evidence.
  if (/^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/.test(clean)) return true;
  const domainCore = domain.toLowerCase().replace(/^www\./, "").split(".")[0] || "";
  const compactAuthor = clean.replace(/^the\s+/i, "").replace(/[^a-z0-9]/g, "");
  if (
    domainCore.length >= 3 &&
    (compactAuthor === domainCore ||
      compactAuthor.includes(domainCore) ||
      domainCore.includes(compactAuthor))
  ) {
    return true;
  }
  const tokens = clean.split(/\s+/).filter(Boolean);
  if (tokens.length < 2) return true;
  return /\b(staff|editorial|editors|newsroom|desk|magazine|times|post|journal|review|press|media|news|podcast|radio|network)\b/i.test(
    clean
  );
}

export function authorMatchesSiteIdentity(
  rawAuthor: string,
  domain: string,
  siteName?: string | null,
  homepageTitle?: string | null
): boolean {
  const trimmed = rawAuthor.trim();
  if (!trimmed) return false;
  const cleanDomain = domain.toLowerCase().replace(/^www\./, "");
  const domainCore = (cleanDomain.split(".")[0] || "").replace(/[^a-z0-9]/g, "");
  const compactAuthor = trimmed
    .toLowerCase()
    .replace(/^the\s+/, "")
    .replace(/[^a-z0-9\u4e00-\u9fff]/g, "");
  if (domainCore.length >= 3 && compactAuthor.length >= 3) {
    if (
      compactAuthor === domainCore ||
      compactAuthor.includes(domainCore) ||
      domainCore.includes(compactAuthor)
    ) {
      return true;
    }
  }
  const authorTokens = trimmed
    .toLowerCase()
    .replace(/[^a-z0-9\u4e00-\u9fff\s]/g, " ")
    .split(/\s+/)
    .filter((t) => t.length >= 3);
  if (authorTokens.length === 0) return false;

  const checkAgainst = (label: string | null | undefined): boolean => {
    if (!label) return false;
    const normLabel = label.toLowerCase();
    return authorTokens.every((tok) => normLabel.includes(tok));
  };

  return checkAgainst(siteName) || checkAgainst(homepageTitle);
}

async function countDistinctCatalogAuthorsForDomain(
  env: AuthorResolveEnv | undefined,
  domain: string
): Promise<{ distinctCount: number; matchingAuthors: string[] }> {
  const bucket = env?.CONTENT_BUCKET;
  if (!bucket) return { distinctCount: 0, matchingAuthors: [] };
  try {
    const obj = await bucket.get("discover/catalog_v1.json");
    if (!obj) return { distinctCount: 0, matchingAuthors: [] };
    const snap = (await obj.json()) as {
      items?: Array<{ source_domain?: string; author_name?: string }>;
    };
    const items = Array.isArray(snap?.items) ? snap.items : [];
    const target = domain.toLowerCase().replace(/^www\./, "");
    const seen = new Set<string>();
    for (const item of items) {
      const itemDomain = (item.source_domain || "").toLowerCase().replace(/^www\./, "");
      if (itemDomain !== target && !itemDomain.endsWith(`.${target}`)) continue;
      const author = (item.author_name || "").trim().toLowerCase().replace(/\s+/g, " ");
      if (!author || author.includes(".") || looksLikePublicationName(author, target)) continue;
      seen.add(author);
      if (seen.size >= 5) break;
    }
    return { distinctCount: seen.size, matchingAuthors: Array.from(seen) };
  } catch {
    return { distinctCount: 0, matchingAuthors: [] };
  }
}

export function extractDistinctAuthorsFromFeedXml(xml: string, domain: string): string[] {
  const authors = new Set<string>();
  const target = domain.toLowerCase().replace(/^www\./, "");
  const patterns = [
    /<dc:creator[^>]*>(?:<!\[CDATA\[)?([\s\S]*?)(?:\]\]>)?<\/dc:creator>/gi,
    /<author[^>]*>[\s\S]*?<name[^>]*>(?:<!\[CDATA\[)?([\s\S]*?)(?:\]\]>)?<\/name>[\s\S]*?<\/author>/gi,
    /<author[^>]*>(?:<!\[CDATA\[)?([^<]{2,80})(?:\]\]>)?<\/author>/gi,
  ];
  for (const re of patterns) {
    let match: RegExpExecArray | null;
    while ((match = re.exec(xml)) !== null) {
      const raw = decodeHtmlEntities(match[1] || "")
        .replace(/<[^>]+>/g, " ")
        .replace(/\s+/g, " ")
        .trim();
      if (!raw || raw.length > 80 || raw.includes("@") || raw.includes("http")) continue;
      const lower = raw.toLowerCase();
      if (looksLikePublicationName(lower, target)) continue;
      authors.add(lower);
      if (authors.size >= 8) return Array.from(authors);
    }
  }
  return Array.from(authors);
}

async function probeRssFeedAuthorCardinality(
  feedUrl: string,
  domain: string
): Promise<{ probeOk: boolean; authors: string[] }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), EXTERNAL_CHECK_TIMEOUT_MS);
  try {
    const resp = await fetch(feedUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      return { probeOk: false, authors: [] };
    }
    const text = (await resp.text()).slice(0, 120_000);
    return { probeOk: true, authors: extractDistinctAuthorsFromFeedXml(text, domain) };
  } catch {
    return { probeOk: false, authors: [] };
  } finally {
    clearTimeout(timer);
  }
}

export interface MultiAuthorClassificationInput {
  domain: string;
  rawAuthor: string;
  catalogDistinctAuthors: string[];
  rssDistinctAuthors: string[];
  rssProbeFailed?: boolean;
  homepageSignals: ExtractedPageSignals | null;
  articleSignals: ExtractedPageSignals | null;
}

export function classifySiteAsMultiAuthor(
  input: MultiAuthorClassificationInput
): { isMultiAuthor: boolean; reason: string } {
  const {
    domain,
    rawAuthor,
    catalogDistinctAuthors,
    rssDistinctAuthors,
    rssProbeFailed,
    homepageSignals,
    articleSignals,
  } = input;



  if (isMultiTenantUgcHost(domain)) {
    return { isMultiAuthor: true, reason: "ugc_platform" };
  }

  if (catalogDistinctAuthors.length >= 2) {
    return { isMultiAuthor: true, reason: "catalog_author_cardinality" };
  }

  const authorUrl = articleSignals?.jsonLdAuthorUrl || homepageSignals?.jsonLdAuthorUrl || null;
  if (authorUrl) {
    try {
      const parsed = new URL(authorUrl);
      const authorHost = parsed.hostname.toLowerCase().replace(/^www\./, "");
      if (
        (authorHost === domain || authorHost.endsWith(`.${domain}`)) &&
        MULTI_AUTHOR_PROFILE_PATH_RE.test(parsed.pathname)
      ) {
        return { isMultiAuthor: true, reason: "json_ld_author_profile_path" };
      }
    } catch {
      // ignore invalid URL
    }
  }

  if (homepageSignals && homepageSignals.jsonLdPersonNames.length >= 2) {
    const first = homepageSignals.jsonLdPersonNames[0];
    if (homepageSignals.jsonLdPersonNames.slice(1).some((other) => namesConflict(first, other))) {
      return { isMultiAuthor: true, reason: "homepage_multiple_persons" };
    }
  }

  const normalizedAuthor = rawAuthor.trim().toLowerCase().replace(/\s+/g, " ");
  const hasHumanAuthorHint =
    normalizedAuthor.length >= 3 &&
    !normalizedAuthor.includes(".") &&
    !looksLikePublicationName(normalizedAuthor, domain);

  const authorMatchesSite =
    hasHumanAuthorHint &&
    authorMatchesSiteIdentity(
      rawAuthor,
      domain,
      homepageSignals?.ogSiteName || articleSignals?.ogSiteName,
      homepageSignals?.displayName
    );

  if (rssDistinctAuthors.length >= 3) {
    return { isMultiAuthor: true, reason: "rss_author_cardinality" };
  }
  if (rssDistinctAuthors.length >= 2 && !authorMatchesSite) {
    return { isMultiAuthor: true, reason: "rss_multiple_authors" };
  }

  const soleRssAuthorMatchesHint =
    hasHumanAuthorHint &&
    rssDistinctAuthors.length === 1 &&
    !namesConflict(rawAuthor, rssDistinctAuthors[0]);
  const soleCatalogAuthorMatchesHint =
    hasHumanAuthorHint &&
    catalogDistinctAuthors.length === 1 &&
    !namesConflict(rawAuthor, catalogDistinctAuthors[0]);
  const homepageCorroboratesOwner =
    hasHumanAuthorHint &&
    Boolean(
      (homepageSignals?.jsonLdAuthorName &&
        !namesConflict(rawAuthor, homepageSignals.jsonLdAuthorName)) ||
        authorMatchesSite ||
        soleRssAuthorMatchesHint ||
        soleCatalogAuthorMatchesHint
    );

  const hasOrgPublisher = Boolean(
    homepageSignals?.jsonLdHasOrganizationPublisher ||
      articleSignals?.jsonLdHasOrganizationPublisher
  );
  if (hasOrgPublisher && !homepageCorroboratesOwner && rssDistinctAuthors.length !== 1) {
    return { isMultiAuthor: true, reason: "json_ld_organization_publisher" };
  }

  if (hasHumanAuthorHint && !homepageCorroboratesOwner) {
    return { isMultiAuthor: true, reason: "unverified_writer_fail_closed" };
  }

  // Hard veto: when the site's own feed is consistently bylined by exactly one writer who
  // conflicts with the requested author, the site belongs to that other person. No amount of
  // catalog/homepage corroboration may override first-party authorship evidence — catalog rows
  // can themselves be poisoned downstream of a wrong attribution, so treating them as ownership
  // proof would make the wrong attribution self-confirming. Owner attribution must never apply.
  const soleRssAuthorConflicts =
    hasHumanAuthorHint &&
    rssDistinctAuthors.length === 1 &&
    namesConflict(rawAuthor, rssDistinctAuthors[0]);
  if (soleRssAuthorConflicts) {
    return { isMultiAuthor: true, reason: "sole_rss_author_conflicts_with_requested_writer" };
  }

  // Fail closed on probe failure: the feed exists but could not be fetched, so the only
  // evidence that could contradict poisoned or misconfigured structured authorship data is
  // unavailable. Treating that as absence of conflict would silently re-enable the
  // self-confirming wrong-owner loop under exactly the flaky-network conditions where probes
  // time out. Route through the exact-byline multi-author path instead; the site is not
  // proven multi-author, but owner attribution is unproven and therefore forbidden.
  if (rssProbeFailed) {
    return { isMultiAuthor: true, reason: "rss_probe_failed_owner_unverifiable" };
  }

  return { isMultiAuthor: false, reason: "verified_personal_site" };
}

export async function discoverPersonalWebsiteForWriter(
  authorName: string,
  env?: AuthorResolveEnv,
  explicitHomepageUrl?: string | null,
  resumeCursor?: string | null
): Promise<{
  domain: string;
  avatarUrl: string | null;
  avatarSource: AuthorAvatarSource;
  bio: string | null;
  feedUrl: string | null;
  sameAs: string[];
  articles: ResolvedAuthorArticle[];
  fetchedPageUrls: string[];
  nextArchiveUrls: string[];
} | null> {
  const parts = authorName
    .trim()
    .toLowerCase()
    .replace(/[^a-z\s-]/g, "")
    .split(/\s+/)
    .filter((p) => p.length >= 2);
  if (parts.length < 2 || parts.length > 3) return null;

  const first = parts[0];
  const last = parts[parts.length - 1];
  const explicitHomepage = (explicitHomepageUrl || "").trim();
  if (!explicitHomepage) return null;
  let homepageUrl: URL;
  try {
    homepageUrl = new URL(explicitHomepage);
  } catch {
    return null;
  }
  if (homepageUrl.protocol !== "https:" && homepageUrl.protocol !== "http:") return null;
  const candidateDomain = homepageUrl.hostname.replace(/^www\./i, "").toLowerCase();
  if (!candidateDomain) return null;
  const page = await fetchHtmlWithTimeout(homepageUrl.toString(), FAST_PROFILE_PROBE_TIMEOUT_MS);
  if (!page || !page.html) return null;
  if (DOMAIN_PARKING_RE.test(page.html.slice(0, 16_000))) return null;

  // Positive ownership gate (defense-in-depth): an author-archive/profile URL path shape
  // (/authors/<slug>, /profile/<slug>, /contributors/<slug>, /by/<slug> …) is structural
  // proof of a multi-author publisher surface — such a URL must never be probed as a
  // personal homepage no matter what the caller passes or the title contains. Real
  // contamination vector: warm revalidation passing a Vox author archive as seedHomepageUrl
  // caused sitewide recommendation rows to persist as wrong-author works.
  try {
    const probePath = new URL(page.finalUrl).pathname.toLowerCase();
    if (/\/(?:authors?|contributors?|writers?|people|profiles?|by|staff|team|columnists?)\/[a-z0-9-]+/.test(probePath)) {
      return null;
    }
  } catch {
    return null;
  }

  const signals = extractSignalsFromHtml(page.html, page.finalUrl, authorName);
  const titleCheck =
    `${signals.displayName || ""} ${signals.ogSiteName || ""} ${signals.metaDescription || ""}`.toLowerCase();
  if (!titleCheck.includes(first) || !titleCheck.includes(last)) {
    return null;
  }

  let avatarUrl: string | null = null;
  let avatarSource: AuthorAvatarSource = "none";
  let verifiedMastodonUrl: string | null = null;
  if (signals.jsonLdAuthorImage) {
    avatarUrl = signals.jsonLdAuthorImage;
    avatarSource = "json_ld_author_image";
  } else if (signals.relMeGithubUser) {
    avatarUrl = `https://github.com/${signals.relMeGithubUser}.png?size=200`;
    avatarSource = "rel_me_github";
  } else if (signals.htmlAvatarImgUrl) {
    avatarUrl = signals.htmlAvatarImgUrl;
    avatarSource = "html_avatar_img";
  } else if (signals.relMeMastodon || signals.mastodonProfileLink) {
    const mastoRef = signals.relMeMastodon || signals.mastodonProfileLink!;
    const masto = await resolveMastodonAvatar(mastoRef);
    if (masto) {
      avatarUrl = masto.avatarUrl;
      avatarSource = "rel_me_mastodon";
      verifiedMastodonUrl = `${mastoRef.origin}/@${mastoRef.username}`;
    }
  } else if (signals.relMeTwitterHandle) {
    avatarUrl = `https://unavatar.io/x/${signals.relMeTwitterHandle}`;
    avatarSource = "rel_me_x";
  } else if (signals.twitterProfileLinkHandle) {
    const candidate = `https://unavatar.io/x/${signals.twitterProfileLinkHandle}?fallback=false`;
    if (await headCheckImageUrl(candidate, EXTERNAL_CHECK_TIMEOUT_MS)) {
      avatarUrl = candidate;
      avatarSource = "twitter_profile_link";
    }
  }

  const sameAs = Array.from(
    new Set([
      `https://${candidateDomain}`,
      ...signals.jsonLdSameAs,
      ...signals.relMeUrls,
      ...(verifiedMastodonUrl ? [verifiedMastodonUrl] : []),
    ])
  );
  let bio = signals.jsonLdAuthorBio || signals.metaDescription || null;
  let feedUrl = signals.feedUrl || null;
  let articles: ResolvedAuthorArticle[] = [];
  const fetchedPageUrls: string[] = [page.finalUrl];
  const nextArchiveUrls: string[] = extractPaginationLinksFromHtml(
    page.html,
    page.finalUrl,
    candidateDomain
  );

  // Layer 1 RSS discovery on verified personal site if `<link rel="alternate">` was declared
  if (signals.feedUrl) {
    const l1 = await discoverAuthorViaLayer1(
      {
        domain: candidateDomain,
        authorName,
        isPersonalSite: true,
        homepageUrl: page.finalUrl,
        homepageHtml: page.html,
      },
      env
    );
    if (l1.feedUrl) {
      feedUrl = l1.feedUrl;
      fetchedPageUrls.push(l1.feedUrl);
    }
    if (!avatarUrl && l1.avatarUrl) {
      avatarUrl = l1.avatarUrl;
      avatarSource = l1.layer === "rsshub" ? "rsshub_feed" : "native_rss_feed";
    }
    if (!bio && l1.bio) bio = l1.bio;
    articles = l1.articles.map((a) =>
      normalizeRegistryArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, candidateDomain),
        source_name: a.source_name || authorName,
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        evidence_url: a.evidence_url ?? null,
      })
    );
  }

  const htmlIndex = await discoverHtmlIndexArticlesWithPagination(
    `https://${candidateDomain}`,
    page,
    signals.indexPageUrls,
    candidateDomain,
    authorName,
    { isPersonalSite: true, authorName, resumeCursor: resumeCursor ?? null }
  );
  fetchedPageUrls.push(...htmlIndex.fetchedUrls);
  nextArchiveUrls.push(...htmlIndex.nextArchiveUrls);
  const seen = new Set(articles.map((a) => canonicalizeArticleUrlForDedup(a.url) || a.url));
  for (const a of htmlIndex.articles) {
    const k = canonicalizeArticleUrlForDedup(a.url) || a.url;
    if (!seen.has(k)) {
      seen.add(k);
      articles.push(normalizeRegistryArticle(a));
    }
  }

  return {
    domain: candidateDomain,
    avatarUrl,
    avatarSource,
    bio,
    feedUrl,
    sameAs,
    articles,
    fetchedPageUrls,
    nextArchiveUrls,
  };
}

// ============================================================================
// Payload Formatting & Layer 3 Persistence Helper
// ============================================================================

function registryRecordXHandle(record: AuthorRegistryRecord): string | null {
  return [record.profile_url, ...(record.same_as || [])]
    .map((url) => (url ? extractXHandleFromAnyUrl(url) : null))
    .find((handle): handle is string => Boolean(handle)) || null;
}

function registryContinuationChannelAvailable(record: AuthorRegistryRecord, env?: AuthorResolveEnv): boolean {
  return Boolean(registryRecordXHandle(record)) || isFirecrawlConfigured(env) || isGoogleNewsRecallEnabled(env);
}

function canRunRegistryContinuationDiscovery(record: AuthorRegistryRecord, catalogCount: number): boolean {
  const lastCount = record.bibliography_continuation_article_count;
  if (typeof lastCount === "number" && Number.isFinite(lastCount) && catalogCount > lastCount) return true;
  const incompleteMs = Date.parse(record.bibliography_continuation_incomplete_at || "");
  if (Number.isFinite(incompleteMs)) {
    const lastAttemptMs = Date.parse(record.bibliography_continuation_attempted_at || "");
    if (
      Number.isFinite(lastAttemptMs) &&
      lastAttemptMs > incompleteMs &&
      Date.now() - lastAttemptMs < CONTINUATION_INCOMPLETE_RETRY_TTL_MS
    ) {
      return false;
    }
    return Date.now() - incompleteMs >= CONTINUATION_INCOMPLETE_RETRY_TTL_MS;
  }
  if (typeof lastCount !== "number" || !Number.isFinite(lastCount)) return true;
  const lastAttemptMs = Date.parse(record.bibliography_continuation_attempted_at || "");
  if (!Number.isFinite(lastAttemptMs)) return true;
  return Date.now() - lastAttemptMs >= CONTINUATION_NEGATIVE_CACHE_TTL_MS;
}

function continuationIncompleteRetryAfterSeconds(record: AuthorRegistryRecord): number | null {
  const incompleteMs = Date.parse(record.bibliography_continuation_incomplete_at || "");
  if (!Number.isFinite(incompleteMs)) return null;
  const elapsedMs = Date.now() - incompleteMs;
  return Math.max(0, Math.ceil((CONTINUATION_INCOMPLETE_RETRY_TTL_MS - elapsedMs) / 1000));
}

function formatRegistryRecordAsPayload(
  record: AuthorRegistryRecord,
  options: {
    requestUrl?: string | null;
    env?: AuthorResolveEnv;
    fromCache: boolean;
    staleWhileRevalidate: boolean;
    pageSize?: number;
  }
): AuthorResolvePayload {
  const publicAvatarUrl = resolveVerifiedWriterAvatarUrl(record, options.requestUrl, options.env);
  const effectiveSource = (record.source || "none") as AuthorAvatarSource;
  const effectiveAvatarSource = (record.avatar_source || effectiveSource) as AuthorAvatarSource;
  const effectiveLayer: AuthorEnrichmentLayer = options.fromCache
    ? "registry_cache"
    : record.enrichment_layer;
  const effectiveStatus: AuthorEnrichmentStatus = options.staleWhileRevalidate
    ? "stale_refreshing"
    : record.enrichment_status === "stale_refreshing"
      ? "completed"
      : record.enrichment_status;

  const { record: healedRecord } = healAuthorRegistryRecord(record);
  const allArticles = healedRecord.articles;
  const limit = Math.max(1, Math.min(MAX_AUTHOR_PAGE_SIZE, options.pageSize ?? DEFAULT_AUTHOR_PAGE_SIZE));
  const firstPageArticles = allArticles.slice(0, limit);
  const { nextArchiveUrls } = mergePaginationLedgers({
    existingFetched: healedRecord.fetched_page_urls,
    existingNext: healedRecord.next_archive_urls,
  });
  const totalCount = healedRecord.article_count;
  const exactCacheFrontier = allArticles.length === firstPageArticles.length && firstPageArticles.length > 0;
  const shouldProbePastExactCacheFrontier =
    exactCacheFrontier &&
    registryContinuationChannelAvailable(record, options.env) &&
    record.bibliography_exhausted !== true &&
    allArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES &&
    canRunRegistryContinuationDiscovery(record, allArticles.length);
  const hasMore =
    allArticles.length > firstPageArticles.length ||
    nextArchiveUrls.length > 0 ||
    shouldProbePastExactCacheFrontier;
  const nextCursor = hasMore ? String(firstPageArticles.length) : null;
  const { contentKinds, sourceDomains } = computeAuthorArticleFacets(allArticles);

  return {
    author_id: record.author_id,
    domain: record.domain,
    display_name: record.display_name,
    is_personal_site: record.is_personal_site,
    avatar_url: publicAvatarUrl,
    avatar_source: effectiveAvatarSource,
    avatar_license: (record.avatar_license as AvatarLicense | null) ?? null,
    avatar_attribution: record.avatar_attribution ?? null,
    feed_url: record.feed_url ?? null,
    bio: record.bio ?? null,
    same_as: Array.isArray(record.same_as) ? record.same_as : [],
    articles: firstPageArticles,
    article_count: totalCount,
    has_more: hasMore,
    next_cursor: nextCursor,
    works_snapshot_hash: record.works_snapshot_hash ?? null,
    works_reconcile_revision: record.works_reconcile_revision ?? 0,
    content_kinds: contentKinds,
    source_domains: sourceDomains,
    source: effectiveSource,
    enrichment_layer: effectiveLayer,
    enrichment_status: effectiveStatus,
    stale_while_revalidate: options.staleWhileRevalidate,
    cached_at: record.cached_at ?? null,
    identity_conflict: Boolean(record.identity_conflict),
    bibliography_exhausted: record.bibliography_exhausted === true,
    unresolved_direct_article_url: record.unresolved_direct_article_url ?? null,
  };
}

function buildAuthorJsonResponse(
  payload: AuthorResolvePayload,
  cacheHeader: "HIT" | "STALE" | "MISS"
): Response {
  const cacheControl =
    cacheHeader === "STALE"
      ? "public, max-age=60, stale-while-revalidate=300"
      : `public, max-age=${CACHE_TTL_SECONDS}`;
  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": cacheControl,
      "X-ReaderPod-Author-Cache": cacheHeader,
    },
  });
}

export function countEditorialBibliographyWorks(
  articles:
    | ReadonlyArray<{
        title: string;
        url: string;
        content_kind?: AuthorContentKind;
        audio_url?: string | null;
        x_article_verified?: boolean;
        x_article_id?: string;
        kind_authoritative?: boolean;
        published_at?: string | null;
        summary?: string | null;
      }>
    | undefined
): number {
  if (!Array.isArray(articles)) return 0;
  return articles.filter((article) => {
    // Count only items that pass objective editorial hygiene. Intermediate archive/index
    // extraction can see catalog, event, chrome, or award-news links before createArticleAppender
    // drops them; counting those rows here would prematurely stop archive/targeted discovery.
    if (!isCleanAuthorWorkItem(article, { isPersonalSite: true })) return false;
    const kind = normalizeAuthorContentKind(article.content_kind, {
      url: article.url,
      title: article.title,
      audioUrl: article.audio_url,
      authoritative: article.kind_authoritative === true,
    });
    if (kind === "article" || kind === "newsletter") return true;
    // X timeline volume is not bibliography evidence. Only a positive long-form proof —
    // FxTwitter's article object or a structural `/article/` URL — may satisfy the textual target.
    return kind === "x_article" && hasVerifiedXArticleEvidence(article);
  }).length;
}

function needsAuthorBibliographyPrecisionHeal(record: AuthorRegistryRecord): boolean {
  return (record.bibliography_precision_version ?? 0) < AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION;
}

function shouldRevalidateIncompleteAuthorRecord(record: AuthorRegistryRecord): boolean {
  if (record.enrichment_status !== "partial" && record.enrichment_status !== "completed") return false;
  // Precision healing is independent of the textual-count target: a registry can be inflated
  // to 20+ by false positives and still require one bounded attribution-verification pass.
  if (needsAuthorBibliographyPrecisionHeal(record)) return true;
  if (record.unresolved_direct_article_url) return true;
  // Unfinished continuation is independent of any count target: a non-empty next-archive
  // ledger means positive exhaustion was never proven, so the record must revalidate
  // (retry wave re-requests the cursor) no matter how many works are already persisted.
  // Cost throttling still applies via retry_after/negative caching downstream.
  if (Array.isArray(record.next_archive_urls) && record.next_archive_urls.length > 0) return true;
  // Open cross-platform bibliographic sources force revalidation independent of any count:
  // an edge that is neither exhausted nor negative-verified nor structurally excluded is an
  // ACTIVE OPEN source — including hydration_incomplete rows that must be retried. Without
  // this a >20-work author with one dropped row would stay permanently partial.
  const edges = Array.isArray((record as { cross_platform_evidence?: unknown[] }).cross_platform_evidence)
    ? ((record as { cross_platform_evidence?: unknown[] }).cross_platform_evidence as Array<Record<string, unknown>>)
    : [];
  for (const edge of edges) {
    if (!edge || typeof edge !== "object") continue;
    const cause = typeof edge.incomplete_cause === "string" ? edge.incomplete_cause : "";
    if (cause === "structurally_unsupported") continue;
    const disposition = typeof edge.disposition === "string" ? edge.disposition : "";
    if (disposition === "negative_verified" || disposition === "excluded_non_bibliographic") continue;
    if (edge.corroborated === false) return true;
    if (cause) return true;
    if (edge.recall_exhausted !== true) return true;
  }
  const editorialWorkCount = countEditorialBibliographyWorks(record.articles);
  const missingPortrait = !record.avatar_r2_key && !record.avatar_source_url;
  const needsBackfill = editorialWorkCount < MIN_SUFFICIENT_ARTICLES || missingPortrait;
  if (!needsBackfill) return false;
  if (record.bibliography_exhausted === true) {
    // Exhaustion is only terminal for records written by the current discovery strategy.
    // Older registries may have been marked exhausted before targeted byline/publication-index
    // discovery existed; those sparse records must be revalidated once instead of staying frozen.
    return (record.bibliography_discovery_version ?? 0) < AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION;
  }
  // Revalidate until the textual bibliography reaches the documented initial target (20)
  // or a legitimate terminal exhausted marker exists. Podcast/video appearances are useful
  // supplemental works, but they must not satisfy the requirement to find the author's articles.
  return true;
}

export function layer1DiscoveryRecoveredWorks(layer1: { layer: "rsshub" | "native_rss" | "none"; articles: ReadonlyArray<unknown> }): boolean {
  return layer1.layer !== "none" && layer1.articles.length > 0;
}

export function layer1RecoveredWorksForProfile(
  layer1: {
    layer: "rsshub" | "native_rss" | "none";
    articles: ReadonlyArray<unknown>;
    rsshubRouteSourceUrl?: string | null;
  },
  profileUrls: ReadonlyArray<string | null | undefined>
): boolean {
  if (!layer1DiscoveryRecoveredWorks(layer1)) return false;
  const profileKeys = new Set(
    profileUrls
      .map((profileUrl) => (profileUrl ? canonicalizeArticleUrlForDedup(profileUrl) : null))
      .filter((key): key is string => Boolean(key))
  );
  const evidenceSourceKey = (article: unknown): string | null => {
    if (!article || typeof article !== "object") return null;
    const raw = (article as { evidence_source_url?: unknown }).evidence_source_url;
    return typeof raw === "string" && raw.trim() ? canonicalizeArticleUrlForDedup(raw) : null;
  };
  if (layer1.layer !== "rsshub") {
    // Native-feed entries carry no RSSHub evidence source. When a native probe is empty and
    // cross-platform RSSHub works were merged in, every entry is explicitly sourced; those
    // supplemental works must not impersonate recovery of the publisher archive itself.
    return layer1.articles.some((article) => {
      const articleSourceKey = evidenceSourceKey(article);
      return !articleSourceKey || profileKeys.has(articleSourceKey);
    });
  }
  const sourceKey = layer1.rsshubRouteSourceUrl ? canonicalizeArticleUrlForDedup(layer1.rsshubRouteSourceUrl) : null;
  if (sourceKey && profileKeys.has(sourceKey)) return true;
  return layer1.articles.some((article) => {
    const articleSourceKey = evidenceSourceKey(article);
    return Boolean(articleSourceKey && profileKeys.has(articleSourceKey));
  });
}

export function didFetchPrimaryBibliographySource(params: {
  domain: string;
  feedUrl: string | null;
  profileUrl: string | null;
  rsshubRoute?: string | null;
  rsshubRouteSourceUrl?: string | null;
  fetchedPageUrls?: string[];
}): boolean {
  const recordDomain = normalizeRegistryDomain(params.domain);
  if (!recordDomain) return false;
  const fetched = new Set(
    (params.fetchedPageUrls || [])
      .map((url) => normalizeArchivePageUrl(url))
      .filter((url): url is string => Boolean(url))
  );
  const bibliographyIndexPathRe = /(?:^|\/)(?:articles?|essays?|writings?|publications?|papers?|works?|posts?|archive)(?:\/|$)/i;
  for (const fetchedUrl of fetched) {
    try {
      const parsed = new URL(fetchedUrl);
      const host = normalizeRegistryDomain(fetchedUrl);
      if (host === recordDomain && bibliographyIndexPathRe.test(parsed.pathname)) {
        return true;
      }
    } catch {
      // ignore malformed ledger entries
    }
  }
  for (const candidate of [params.profileUrl, params.feedUrl]) {
    if (!candidate || normalizeRegistryDomain(candidate) !== recordDomain) continue;
    const canonical = normalizeArchivePageUrl(candidate);
    if (canonical && fetched.has(canonical)) return true;
  }
  if (
    params.rsshubRoute &&
    params.profileUrl &&
    normalizeRegistryDomain(params.profileUrl) === recordDomain &&
    params.rsshubRouteSourceUrl &&
    normalizeRegistryDomain(params.rsshubRouteSourceUrl) === recordDomain
  ) {
    // A successful RSSHub route result is itself proof that the route was fetched in both HTTP
    // and container transports. Require primary-domain route provenance so a secondary publisher's
    // successful cross-media route cannot masquerade as the primary bibliography source.
    return true;
  }
  return false;
}

async function enqueueIncompleteAuthorRevalidation(
  record: AuthorRegistryRecord,
  env: AuthorResolveEnv | undefined,
  ctx: ExecutionContext | undefined,
  params?: { articleUrl?: string | null; handle?: string | null }
): Promise<void> {
  if (!shouldRevalidateIncompleteAuthorRecord(record)) return;
  const legacyExhaustedStrategy =
    record.bibliography_exhausted === true &&
    (record.bibliography_discovery_version ?? 0) < AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION;
  const precisionHealRequired = needsAuthorBibliographyPrecisionHeal(record);
  const enqueuePromise = enqueueAuthorEnrichJob(
    env,
    {
      authorId: record.author_id,
      domain: record.domain,
      authorName: record.display_name,
      articleUrl: params?.articleUrl ?? record.unresolved_direct_article_url ?? null,
      handle: params?.handle ?? null,
      trigger: "incomplete_revalidate",
      // Strategy-upgrade revalidation uses a forced refresh when it runs, but still respects
      // the incomplete-revalidation negative cache. Automatic paid discovery must never bypass
      // cost dedup; only an explicit user-initiated refresh may do that.
      forceRefresh: legacyExhaustedStrategy || precisionHealRequired,
      dedupTtlMs: INCOMPLETE_REVALIDATION_NEGATIVE_CACHE_TTL_MS,
    },
    ctx
  ).catch(() => ({ enqueued: false, reason: "enqueue_error" }));
  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(enqueuePromise);
  } else {
    await enqueuePromise;
  }
}

export function createArticleAppender(
  maxCount = MAX_RESOLVED_ARTICLES,
  cleanOptions?: { authorName?: string | null; isPersonalSite?: boolean }
) {
  const articles: ResolvedAuthorArticle[] = [];
  const indexByUrl = new Map<string, number>();
  const indexByTitle = new Map<string, number>();
  const titleDomainsByKey = new Map<string, Set<string>>();
  const indexByXArticleId = new Map<string, number>();

  const mergeInto = (existing: ResolvedAuthorArticle, incoming: ResolvedAuthorArticle) => {
    // First-party byline provenance unions at the appender layer too: a shallow feed row
    // already inside the appender must never suppress the archive adapter's exact
    // publishedBylines for the same work — same union semantics as the registry merge,
    // which stays as the second line of defense.
    const existingBylines = Array.isArray((existing as { byline_authors?: string[] }).byline_authors)
      ? ((existing as { byline_authors?: string[] }).byline_authors as string[])
      : [];
    const incomingBylines = Array.isArray((incoming as { byline_authors?: string[] }).byline_authors)
      ? ((incoming as { byline_authors?: string[] }).byline_authors as string[])
      : [];
    if (incomingBylines.length > 0) {
      const seen = new Set(existingBylines.map((n) => n.trim().toLowerCase().replace(/\s+/g, " ")));
      const union = [...existingBylines];
      for (const name of incomingBylines) {
        const key = name.trim().toLowerCase().replace(/\s+/g, " ");
        if (!key || seen.has(key)) continue;
        seen.add(key);
        union.push(name.trim());
      }
      (existing as { byline_authors?: string[] }).byline_authors = union;
    }
    if (!(existing as { author_name?: string | null }).author_name && (incoming as { author_name?: string | null }).author_name) {
      (existing as { author_name?: string | null }).author_name = (incoming as { author_name?: string | null }).author_name;
    }
    if (!existing.cover_image_url && incoming.cover_image_url) {
      existing.cover_image_url = incoming.cover_image_url;
    }
    if (!existing.published_at && incoming.published_at) {
      existing.published_at = incoming.published_at;
    }
    if (!existing.summary && incoming.summary) {
      existing.summary = incoming.summary;
    }
    if (!existing.source_name && incoming.source_name) {
      existing.source_name = incoming.source_name;
    }
    if (!existing.source_domain && incoming.source_domain) {
      existing.source_domain = incoming.source_domain;
    }
    if (!existing.audio_url && incoming.audio_url) {
      existing.audio_url = incoming.audio_url;
    }
    if (!existing.evidence_url && incoming.evidence_url) {
      existing.evidence_url = incoming.evidence_url;
    }
    if (!existing.evidence_source_url && incoming.evidence_source_url) {
      existing.evidence_source_url = incoming.evidence_source_url;
    }
    // Platform-person identity unions identically: a shallow feed/rss row for the same
    // work must not erase the first-party substack uid/handle the archive walk carries.
    // Without this, keyed publisher-edge bindings can never be written (the pilot defect).
    if (!(existing as { substack_user_id?: string | null }).substack_user_id && (incoming as { substack_user_id?: string | null }).substack_user_id) {
      (existing as { substack_user_id?: string | null }).substack_user_id = (incoming as { substack_user_id?: string | null }).substack_user_id || null;
    }
    if (!(existing as { substack_byline_handle?: string | null }).substack_byline_handle && (incoming as { substack_byline_handle?: string | null }).substack_byline_handle) {
      (existing as { substack_byline_handle?: string | null }).substack_byline_handle = (incoming as { substack_byline_handle?: string | null }).substack_byline_handle || null;
    }
    if (!existing.x_article_id && incoming.x_article_id) {
      existing.x_article_id = incoming.x_article_id;
    }
    if (!existing.x_source_post_id && incoming.x_source_post_id) {
      existing.x_source_post_id = incoming.x_source_post_id;
    }
    if (!existing.x_discovery_endpoint && incoming.x_discovery_endpoint) {
      existing.x_discovery_endpoint = incoming.x_discovery_endpoint;
    }
    if (!existing.x_discovery_cursor && incoming.x_discovery_cursor) {
      existing.x_discovery_cursor = incoming.x_discovery_cursor;
    }
    if (incoming.x_article_verified === true) {
      existing.x_article_verified = true;
    }
    // Kind/evidence precedence: a row re-verified by a deep archive/adapter carries a
    // more specific kind and authoritative provenance than a first-screen sliding-feed
    // row. Non-generic kinds outrank generic "article", and when the kind upgrades the
    // archive evidence replaces the weaker feed provenance instead of first-write-wins.
    const kindRank = (kind: string | undefined): number => {
      switch (kind) {
        case "newsletter": return 5;
        case "x_article": return 5;
        case "podcast": return 4;
        case "video": return 4;
        case "discussion": return 3;
        case "qanda": return 3;
        case "book": return 2;
        case "excluded_non_article": return 1;
        case "article": return 1;
        default: return 0;
      }
    };
    // Registry evidence precedence governs collapse: real audio evidence is the strongest
    // podcast signal; otherwise exactly one authoritative (structured first-party archive)
    // side beats weak inference regardless of kind rank. Only when both sides have the same
    // evidence strength does kind specificity decide. The authoritative-provenance flag is
    // the union because the winning side is authoritative whenever exactly one side is.
    const existingRank = kindRank(existing.content_kind);
    const incomingRank = kindRank(incoming.content_kind);
    const existingAuthoritative = (existing as { kind_authoritative?: boolean }).kind_authoritative === true;
    const incomingAuthoritative = (incoming as { kind_authoritative?: boolean }).kind_authoritative === true;
    const mergedAudioUrl = existing.audio_url ?? incoming.audio_url;
    const hasAudioEvidence = typeof mergedAudioUrl === "string" && /^https?:\/\//.test(mergedAudioUrl);
    let incomingKindWins = false;
    let mergedKind = existing.content_kind;
    if (hasAudioEvidence) {
      incomingKindWins = existing.content_kind !== "podcast";
      mergedKind = "podcast";
    } else if (incomingAuthoritative && !existingAuthoritative) {
      incomingKindWins = true;
      mergedKind = incoming.content_kind;
    } else if (existingAuthoritative && !incomingAuthoritative) {
      mergedKind = existing.content_kind;
    } else if (incomingRank > existingRank) {
      incomingKindWins = true;
      mergedKind = incoming.content_kind;
    }
    if (incomingKindWins) {
      existing.content_kind = mergedKind;
      if (incoming.evidence_source_url) existing.evidence_source_url = incoming.evidence_source_url;
      if (incoming.evidence_url) existing.evidence_url = incoming.evidence_url;
    } else {
      existing.content_kind = mergedKind;
    }
    const mergedAuthoritative = existingAuthoritative || incomingAuthoritative;
    (existing as { kind_authoritative?: boolean }).kind_authoritative = mergedAuthoritative || undefined;
    const incomingAttributionVersion = incoming.author_attribution_precision_version ?? 0;
    if (incomingAttributionVersion > (existing.author_attribution_precision_version ?? 0)) {
      existing.author_attribution_precision_version = incomingAttributionVersion;
    }
    const incomingEvidenceAttemptVersion = incoming.author_attribution_evidence_attempted_version ?? 0;
    if (incomingEvidenceAttemptVersion > (existing.author_attribution_evidence_attempted_version ?? 0)) {
      existing.author_attribution_evidence_attempted_version = incomingEvidenceAttemptVersion;
    }
  };

  const append = (article: ResolvedAuthorArticle) => {
    if (!isCleanAuthorWorkItem(article, cleanOptions)) return;
    const normalized = normalizeRegistryArticle(article);
    const urlKey = canonicalizeArticleUrlForDedup(normalized.url);
    // article/newsletter classification differs across harvest paths for the same post
    // (HTML index vs archive API), so kind must not partition the duplicate key — podcasts
    // and videos still partition because a podcast episode and its essay are distinct works.
    const kindPartition = normalized.content_kind === "podcast" || normalized.content_kind === "video" || normalized.content_kind === "book" ? normalized.content_kind : "text";
    const titleKey = `${kindPartition}:${normalized.title.trim().toLowerCase()}`;
    if (!urlKey || !titleKey) return;

    const xArticleIdKey = normalized.x_article_id || null;
    let existingIdx =
      (xArticleIdKey ? indexByXArticleId.get(xArticleIdKey) : undefined) ??
      indexByUrl.get(urlKey);
    const titleDomain = normalizeRegistryDomain(normalized.source_domain || extractArticleOwnDomain(normalized.url, ""));
    if (existingIdx === undefined && normalized.x_article_verified !== true) {
      const titleIndex = indexByTitle.get(titleKey);
      const titleDomains = titleDomainsByKey.get(titleKey);
      if (titleIndex !== undefined && titleDomains && !titleDomains.has(titleDomain)) {
        existingIdx = titleIndex;
      } else if (titleIndex !== undefined && titleDomains && titleDomains.has(titleDomain)) {
        // Same-domain republication: identical canonical title plus matching summary is a
        // duplicate publish (Substack double-post, CMS re-publish with a new slug), not two
        // works. Recurring same-title series without matching summaries stay distinct.
        const existing = articles[titleIndex];
        const existingSummary = (existing.summary || "").trim().toLowerCase();
        const incomingSummary = (normalized.summary || "").trim().toLowerCase();
        // Feed/archive sources truncate summaries at different lengths, so strict equality
        // misses real duplicates. Shared-prefix fingerprint: one summary must be a prefix
        // of the other (or equal) with enough substance to exclude empty/one-word collisions.
        const summariesMatch =
          existingSummary &&
          incomingSummary &&
          (existingSummary === incomingSummary ||
            (existingSummary.length >= 40 && incomingSummary.startsWith(existingSummary)) ||
            (incomingSummary.length >= 40 && existingSummary.startsWith(incomingSummary)));
        if (summariesMatch) {
          existingIdx = titleIndex;
        }
      }
    }
    if (existingIdx !== undefined) {
      mergeInto(articles[existingIdx], normalized);
      if (xArticleIdKey && !indexByXArticleId.has(xArticleIdKey)) {
        indexByXArticleId.set(xArticleIdKey, existingIdx);
      }
      return;
    }

    if (articles.length >= maxCount) return;
    const idx = articles.length;
    indexByUrl.set(urlKey, idx);
    if (!indexByTitle.has(titleKey)) indexByTitle.set(titleKey, idx);
    const titleDomains = titleDomainsByKey.get(titleKey) || new Set<string>();
    titleDomains.add(titleDomain);
    titleDomainsByKey.set(titleKey, titleDomains);
    if (xArticleIdKey) indexByXArticleId.set(xArticleIdKey, idx);
    articles.push({ ...normalized });
  };

  return { articles, append };
}

export async function discoverOfficialArchiveFeedArticles(
  input: {
    authorName: string;
    archiveUrls: ReadonlyArray<string>;
    /** Bounded archive HTML already fetched by upstream discovery, keyed by exact archive URL. */
    archiveHtmlByUrl?: Readonly<Record<string, string | { html: string; finalUrl?: string }>>;
    maxArchives?: number;
    maxArticlesPerArchive?: number;
  },
  env?: RssHubEnv
): Promise<{
  articles: Layer1Article[];
  feedUrls: string[];
  rsshubRoutes: string[];
  archiveUrls: string[];
  nextArchiveUrls: string[];
  layers: Array<"rsshub" | "native_rss">;
  sourceFeeds: AuthorSourceFeedReference[];
}> {
  const maxArchives = input.maxArchives ?? 2;
  // 20 was the exact-N completion fingerprint: a feed serving hundreds of archive items
  // must be harvested to the persistence budget, not the first page. The ledger and
  // continuation machinery bound cost across waves; recall must not be pre-capped here.
  const maxArticlesPerArchive = input.maxArticlesPerArchive ?? MAX_PERSISTED_AUTHOR_ARTICLES;
  const articles: Layer1Article[] = [];
  const feedUrls: string[] = [];
  const rsshubRoutes: string[] = [];
  const archiveUrls: string[] = [];
  const nextArchiveUrls: string[] = [];
  const layers: Array<"rsshub" | "native_rss"> = [];
  const sourceFeeds: AuthorSourceFeedReference[] = [];
  const seenArchiveKeys = new Set<string>();
  const seenHosts = new Set<string>();
  let probes = 0;

  for (const rawArchiveUrl of input.archiveUrls) {
    if (probes >= maxArchives) break;
    let parsed: URL;
    try {
      parsed = new URL(rawArchiveUrl);
    } catch {
      continue;
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") continue;
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (!host || seenHosts.has(host)) continue;
    if (!isHighPrecisionEditorialArchiveUrl(rawArchiveUrl, input.authorName)) continue;
    const archiveKey = canonicalizeArticleUrlForDedup(rawArchiveUrl);
    if (!archiveKey || seenArchiveKeys.has(archiveKey)) continue;
    seenArchiveKeys.add(archiveKey);
    seenHosts.add(host);
    probes += 1;

    try {
      let archiveHtml: string | null = null;
      let archiveFinalUrl = rawArchiveUrl;
      const upstreamHtml = input.archiveHtmlByUrl?.[rawArchiveUrl];
      if (typeof upstreamHtml === "string") {
        archiveHtml = upstreamHtml;
      } else if (upstreamHtml && typeof upstreamHtml === "object") {
        archiveHtml = upstreamHtml.html;
        if (typeof upstreamHtml.finalUrl === "string" && upstreamHtml.finalUrl.trim()) {
          archiveFinalUrl = upstreamHtml.finalUrl;
        }
      }
      if (!archiveHtml) {
        const directArchivePage = await fetchHtmlWithTimeout(rawArchiveUrl, FAST_PROFILE_PROBE_TIMEOUT_MS, MAX_AUTHOR_ARCHIVE_HTML_CHARS);
        if (directArchivePage) {
          archiveHtml = directArchivePage.html;
          archiveFinalUrl = directArchivePage.finalUrl || rawArchiveUrl;
        }
      }
      if (archiveHtml) {
        for (const nextUrl of extractPaginationLinksFromHtml(archiveHtml, archiveFinalUrl, host)) {
          if (!nextArchiveUrls.includes(nextUrl) && nextArchiveUrls.length < 20) nextArchiveUrls.push(nextUrl);
        }
      }
      const layer1 = await discoverAuthorViaLayer1(
        {
          domain: host,
          authorName: input.authorName,
          isPersonalSite: false,
          profileUrl: archiveFinalUrl,
          profileHtml: archiveHtml,
          maxArticles: maxArticlesPerArchive,
        },
        env
      );
      const layer1Succeeded = layer1.layer !== "none" && layer1.articles.length > 0;
      let archiveArticles = layer1.articles;
      let archiveLayer: "rsshub" | "native_rss" | "none" = layer1.layer;
      if (!layer1Succeeded) {
        // High-precision author archive HTML already contains dated work cards on many modern
        // publisher sites. If neither RSSHub nor an author-scoped feed can adapt the archive,
        // use generic work-card extraction only when the card itself carries exact author context;
        // otherwise recommendation/related-story links would be attributed to the archive owner.
        archiveArticles = archiveHtml
          ? extractArticlesFromHtml(archiveHtml, archiveFinalUrl, host, host, {
              isPersonalSite: false,
              authorName: input.authorName,
            })
              .filter((article) => article.author_name === input.authorName)
              .slice(0, maxArticlesPerArchive)
              .map((article) => ({
                title: article.title,
                url: article.url,
                published_at: article.published_at ?? null,
                summary: article.summary ?? null,
                source_name: article.source_name ?? host,
                cover_image_url: article.cover_image_url ?? null,
                author_name: input.authorName,
                evidence_url: archiveFinalUrl,
                evidence_source_url: archiveFinalUrl,
                ...(article.content_kind === "podcast" || article.content_kind === "video"
                  ? { content_kind: article.content_kind }
                  : {}),
                audio_url: article.audio_url ?? null,
              }))
          : [];
        archiveLayer = archiveArticles.length > 0 ? "native_rss" : "none";
      }
      archiveArticles = archiveArticles.filter((article) =>
        isCleanAuthorWorkItem(article, { authorName: input.authorName, isPersonalSite: false })
      );
      if (archiveLayer === "none" || archiveArticles.length === 0) continue;
      archiveUrls.push(rawArchiveUrl);
      layers.push(archiveLayer);
      if (layer1Succeeded && layer1.feedUrl) feedUrls.push(layer1.feedUrl);
      if (layer1Succeeded && layer1.rsshubRoute) rsshubRoutes.push(layer1.rsshubRoute);
      const archiveSourceFeeds = layer1Succeeded ? [...(layer1.sourceFeeds || [])] : [];
      if (archiveSourceFeeds.length === 0) {
        archiveSourceFeeds.push({
          layer: archiveLayer,
          sourceUrl: archiveFinalUrl,
          feedUrl: layer1Succeeded ? layer1.feedUrl || layer1.discoveryFeedUrl || null : null,
          rsshubRoute: layer1Succeeded ? layer1.rsshubRoute || layer1.discoveryRsshubRoute || null : null,
          rsshubRouteSourceUrl: layer1Succeeded
            ? layer1.rsshubRouteSourceUrl || layer1.discoveryRsshubRouteSourceUrl || archiveFinalUrl
            : archiveFinalUrl,
        });
      }
      for (const sourceFeed of archiveSourceFeeds) {
        sourceFeeds.push({
          layer: sourceFeed.layer,
          // The archive/profile page is the durable provenance even when the transport feed is
          // a local RSSHub/container URL. Without this, sequential enrichment cannot re-harvest
          // the verified cross-platform source after the current run ends.
          sourceUrl: sourceFeed.sourceUrl || archiveFinalUrl,
          feedUrl: sourceFeed.feedUrl || null,
          rsshubRoute: sourceFeed.rsshubRoute || null,
          rsshubRouteSourceUrl: sourceFeed.rsshubRouteSourceUrl || archiveFinalUrl,
        });
      }
      articles.push(...archiveArticles.slice(0, maxArticlesPerArchive));
    } catch {
      // Official-feed discovery is a supplemental recall path. A failing adapter on one
      // publication must not prevent other archives or Firecrawl evidence from being used.
    }
  }

  return { articles, feedUrls, rsshubRoutes, archiveUrls, nextArchiveUrls, layers, sourceFeeds };
}

function determineEnrichmentLayer(
  layer1Kind: "rsshub" | "native_rss" | "none",
  usedFirecrawl: boolean,
  fallbackKind: AuthorEnrichmentLayer
): AuthorEnrichmentLayer {
  if ((layer1Kind === "rsshub" || layer1Kind === "native_rss") && usedFirecrawl) {
    return "rsshub_and_firecrawl";
  }
  if (usedFirecrawl) return "firecrawl";
  if (layer1Kind === "rsshub") return "rsshub";
  if (layer1Kind === "native_rss") return "native_rss";
  return fallbackKind;
}

function determineEnrichmentStatus(
  avatarUrl: string | null,
  articleCount: number,
  isPublicationPlaceholder: boolean,
  archiveLedgerIncomplete: boolean = false
): AuthorEnrichmentStatus {
  if (isPublicationPlaceholder) return "partial";
  // "completed" means the pipeline finished AND no unresolved archive recall ledger
  // remains. A non-empty next_archive_urls ledger (failed cursor page, unfetched
  // pagination frontier) means recall is not provably exhaustive, so the record must
  // stay partial and eligible for continuation regardless of how many works are cached.
  if (!archiveLedgerIncomplete && avatarUrl && articleCount >= MIN_COMPLETED_ARTICLES) return "completed";
  if (avatarUrl || articleCount > 0) return "partial";
  return "partial";
}

function registryArticleAsAttributionCandidate(article: RegistryAuthorArticle): FirecrawlAuthorArticle {
  return {
    title: article.title,
    url: article.url,
    published_at: article.published_at ?? null,
    summary: article.summary ?? null,
    source_name: article.source_name ?? null,
    source_domain: article.source_domain ?? null,
    cover_image_url: article.cover_image_url ?? null,
    author_name: null,
    content_kind: article.content_kind,
    audio_url: article.audio_url ?? null,
    x_article_verified: article.x_article_verified,
  };
}

function registryBookProductUrlHasAuthorSlug(article: RegistryAuthorArticle, authorName: string): boolean {
  const kind = normalizeAuthorContentKind(article.content_kind, {
    url: article.url,
    title: article.title,
    audioUrl: article.audio_url,
  });
  if (kind !== "book") return false;
  const normalizedName = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, " ")
    .trim();
  if (!normalizedName) return false;
  try {
    const path = new URL(article.url).pathname.toLowerCase();
    const hyphenSlug = normalizedName.replace(/\s+/g, "-");
    const compactSlug = normalizedName.replace(/\s+/g, "");
    return Boolean(
      (hyphenSlug.length >= 6 && (path.includes(`/by-${hyphenSlug}`) || path.includes(`-by-${hyphenSlug}`))) ||
        (compactSlug.length >= 6 && (path.includes(`/by-${compactSlug}`) || path.includes(`-by-${compactSlug}`)))
    );
  } catch {
    return false;
  }
}

function registryArticleHasExplicitAttribution(article: RegistryAuthorArticle, authorName: string): boolean {
  if (registryBookProductUrlHasAuthorSlug(article, authorName)) return true;
  // First-party exact bylines are the strongest documented authorship evidence — a row whose
  // byline_authors contains the target (including coauthored rows) IS explicitly attributed
  // and must not re-enter expensive Jev/page-evidence verification during healing.
  const target = normalizedExactPersonName(authorName);
  const bylines = Array.isArray((article as { byline_authors?: string[] }).byline_authors)
    ? ((article as { byline_authors?: string[] }).byline_authors as string[])
    : [];
  if (target && bylines.some((name) => normalizedExactPersonName(String(name)) === target)) return true;
  // Exact author_name preserved from card evidence counts when it matches exactly —
  // the provenance-stripping fix makes this field trustworthy from the extraction boundary.
  const cardName = typeof (article as { author_name?: string | null }).author_name === "string"
    ? normalizedExactPersonName((article as { author_name?: string | null }).author_name as string)
    : "";
  return hasExplicitAuthorAttribution(
    {
      title: article.title,
      url: article.url,
      summary: article.summary ?? null,
      author_name: cardName || null,
      page_evidence: null,
    },
    authorName
  );
}

async function verifyLegacyRegistryAttribution(
  articles: RegistryAuthorArticle[],
  input: {
    authorName: string;
    primaryDomain: string;
    bio?: string | null;
  },
  env: AuthorResolveEnv | undefined
): Promise<{ articles: RegistryAuthorArticle[]; completed: boolean; uncertainCount: number; acceptedCount: number; unevaluatedCount: number }> {
  const explicitKeys = new Set<string>();
  const uncertain: RegistryAuthorArticle[] = [];
  for (const article of articles) {
    const key = canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, "");
    const articleHost = normalizeDomain(null, article.url);
    const verifiedXArticle = Boolean(
      articleHost && isXHost(articleHost) && hasVerifiedXArticleEvidence(article)
    );
    const attributionPrecisionVerified =
      (article.author_attribution_precision_version ?? 0) >= AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION;
    if (verifiedXArticle || attributionPrecisionVerified || registryArticleHasExplicitAttribution(article, input.authorName)) {
      explicitKeys.add(key);
    } else {
      uncertain.push(article);
    }
  }

  // Rows whose publisher evidence failed in a prior pass are preserved, but they must not
  // repeatedly consume the bounded evidence prefix before never-attempted rows. Keep their
  // relative order while putting fresh rows first; once all fresh rows have had a chance,
  // failed rows are retried naturally in case the publisher block was transient.
  uncertain.sort((a, b) => {
    const aAttempted = (a.author_attribution_evidence_attempted_version ?? 0) >= AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION ? 1 : 0;
    const bAttempted = (b.author_attribution_evidence_attempted_version ?? 0) >= AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION ? 1 : 0;
    return aAttempted - bAttempted;
  });

  if (uncertain.length === 0) {
    return { articles, completed: true, uncertainCount: 0, acceptedCount: 0, unevaluatedCount: 0 };
  }
  const verification = await verifyCrossWebCandidatesWithJev(
    env,
    uncertain.map(registryArticleAsAttributionCandidate),
    {
      authorName: input.authorName,
      primaryDomain: input.primaryDomain,
      bio: input.bio,
      knownTitles: articles.slice(0, 5).map((article) => article.title),
    },
    { unattributedFallback: "reject", fetchPageEvidence: true, preserveUnavailableEvidence: true }
  );
  const acceptedKeys = new Set(
    verification.accepted
      .map((article) => canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, ""))
      .filter(Boolean)
  );
  const unevaluatedKeys = new Set(
    verification.unevaluated
      .map((article) => canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, ""))
      .filter(Boolean)
  );
  const unevaluatedCandidatesByKey = new Map<string, FirecrawlAuthorArticle>();
  for (const article of verification.unevaluated) {
    const key = canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, "");
    if (key) unevaluatedCandidatesByKey.set(key, article);
  }
  const healed = articles
    .filter((article) => {
      const key = canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, "");
      return explicitKeys.has(key) || acceptedKeys.has(key) || unevaluatedKeys.has(key);
    })
    .map((article) => {
      const key = canonicalizeArticleUrlForDedup(article.url) || article.url.toLowerCase().replace(/\/+$/, "");
      if (explicitKeys.has(key) || acceptedKeys.has(key)) {
        return {
          ...article,
          author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        };
      }
      const unevaluatedCandidate = unevaluatedCandidatesByKey.get(key);
      if (unevaluatedCandidate?.page_evidence_fetch_failed === true) {
        return {
          ...article,
          author_attribution_evidence_attempted_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        };
      }
      return article;
    });
  return {
    articles: healed,
    completed: !verification.incomplete,
    uncertainCount: uncertain.length,
    acceptedCount: verification.accepted.length,
    unevaluatedCount: verification.unevaluated.length,
  };
}

function isXTimelineFeedUrl(feedUrl: string | null | undefined): boolean {
  if (!feedUrl) return false;
  try {
    return /^\/twitter\/user\//i.test(new URL(feedUrl).pathname);
  } catch {
    return false;
  }
}

export function resolvePersistedAuthorSubscriptionReferences(
  feedUrl: string | null | undefined,
  rsshubRoute: string | null | undefined
): { feedUrl: string | null; rsshubRoute: string | null } {
  return {
    feedUrl: isXTimelineFeedUrl(feedUrl) ? null : feedUrl ?? null,
    rsshubRoute: isXTimelineRssHubRoute(rsshubRoute) ? null : rsshubRoute ?? null,
  };
}

function canonicalIdentityComparisonKey(rawUrl: string | null | undefined): string {
  const canonical = canonicalizeIdentityUrl((rawUrl || "").trim());
  return (canonical || (rawUrl || "").trim()).toLowerCase().replace(/\/+$/, "");
}

function wikidataQidFromIdentityUrl(rawUrl: string): string | null {
  const match = /\/wiki\/(Q\d+)(?:[/?#]|$)/i.exec(rawUrl);
  return match ? match[1].toUpperCase() : null;
}

function isHostedMultiAuthorPlatformIdentity(rawUrl: string): boolean {
  try {
    const host = new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
    return host === "substack.com" || host.endsWith(".substack.com") || host === "medium.com" || host.endsWith(".medium.com");
  } catch {
    return false;
  }
}

function isWeakRevalidatableIdentityUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "wikidata.org" || host.endsWith(".wikipedia.org") || host === "x.com" || host === "twitter.com") {
      return false;
    }
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (isHostedMultiAuthorPlatformIdentity(rawUrl)) return true;
    return segments.length > 0;
  } catch {
    return false;
  }
}

/**
 * Merge newly observed identity links without immortalizing legacy weak identities.
 * Strong identifiers remain cumulative because they are stable identity memory; weak
 * publisher/platform profile links must be re-observed in the latest full graph snapshot.
 */
export function mergeSameAsWithIdentityRevalidation(
  incomingSameAs: ReadonlyArray<string>,
  existingSameAs: ReadonlyArray<string> = [],
  maxCount = 25
): string[] {
  const incoming = Array.from(
    new Map(
      incomingSameAs
        .map((url) => (url || "").trim())
        .filter(Boolean)
        .map((url) => [canonicalIdentityComparisonKey(url), url] as const)
    ).values()
  );
  if (!incoming.length) {
    return Array.from(new Set(existingSameAs.map((url) => (url || "").trim()).filter(Boolean))).slice(0, maxCount);
  }

  const incomingKeys = new Set(incoming.map((url) => canonicalIdentityComparisonKey(url)));
  const incomingWikidataQids = new Set(
    incoming.map(wikidataQidFromIdentityUrl).filter((qid): qid is string => Boolean(qid))
  );
  const merged = [...incoming];
  const mergedKeys = new Set(incomingKeys);

  for (const rawUrl of existingSameAs) {
    const url = (rawUrl || "").trim();
    if (!url) continue;
    const key = canonicalIdentityComparisonKey(url);
    if (!key || mergedKeys.has(key)) continue;
    const existingQid = wikidataQidFromIdentityUrl(url);
    if (existingQid && incomingWikidataQids.size > 0 && !incomingWikidataQids.has(existingQid)) continue;
    if (isWeakRevalidatableIdentityUrl(url)) continue;
    merged.push(url);
    mergedKeys.add(key);
    if (merged.length >= maxCount) break;
  }
  return merged.slice(0, maxCount);
}

function authorSourceFeedHasVerifiedWork(
  sourceFeed: AuthorSourceFeedReference,
  articles: ReadonlyArray<Pick<RegistryAuthorArticle, "evidence_url" | "evidence_source_url">>
): boolean {
  const sourceKeys = new Set(
    [sourceFeed.sourceUrl, sourceFeed.rsshubRouteSourceUrl, sourceFeed.feedUrl]
      .map((url) => canonicalIdentityComparisonKey(url))
      .filter(Boolean)
  );
  if (sourceKeys.size === 0) return false;
  return articles.some((article) =>
    [article.evidence_source_url, article.evidence_url].some((url) => {
      const key = canonicalIdentityComparisonKey(url);
      return Boolean(key && sourceKeys.has(key));
    })
  );
}

export function mergeAuthorSourceFeedReferences(
  currentFeeds: ReadonlyArray<AuthorSourceFeedReference> = [],
  existingFeeds: ReadonlyArray<AuthorSourceFeedReference> = [],
  maxCount = 12
): AuthorSourceFeedReference[] {
  const normalized = (sourceFeed: AuthorSourceFeedReference): AuthorSourceFeedReference | null => {
    if (!sourceFeed || (!sourceFeed.sourceUrl && !sourceFeed.feedUrl && !sourceFeed.rsshubRoute)) return null;
    const feedUrl = sourceFeed.feedUrl || null;
    const rsshubRoute = sourceFeed.rsshubRoute || null;
    // X social timelines are controlled discovery evidence only, never canonical
    // subscription transports. This also heals legacy rows that saved them before
    // the articles-only enumeration contract existed.
    if (isXTimelineFeedUrl(feedUrl) || isXTimelineRssHubRoute(rsshubRoute)) return null;
    return {
      layer: sourceFeed.layer,
      sourceUrl: sourceFeed.sourceUrl || null,
      feedUrl,
      rsshubRoute,
      rsshubRouteSourceUrl: sourceFeed.rsshubRouteSourceUrl || null,
    };
  };
  const identityKeyFor = (sourceFeed: AuthorSourceFeedReference): string =>
    (
      canonicalIdentityComparisonKey(sourceFeed.sourceUrl) ||
      canonicalIdentityComparisonKey(sourceFeed.rsshubRouteSourceUrl) ||
      sourceFeed.rsshubRoute ||
      canonicalIdentityComparisonKey(sourceFeed.feedUrl) ||
      ""
    ).toLowerCase();
  const exactKeyFor = (sourceFeed: AuthorSourceFeedReference): string =>
    `${identityKeyFor(sourceFeed)}:${sourceFeed.feedUrl || ""}:${sourceFeed.rsshubRoute || ""}`.toLowerCase();

  const existingTransportByIdentity = new Map<string, AuthorSourceFeedReference>();
  for (const raw of existingFeeds) {
    const sourceFeed = normalized(raw);
    if (!sourceFeed || (!sourceFeed.feedUrl && !sourceFeed.rsshubRoute)) continue;
    const identityKey = identityKeyFor(sourceFeed);
    if (!existingTransportByIdentity.has(identityKey)) existingTransportByIdentity.set(identityKey, sourceFeed);
  }
  const currentTransportIdentities = new Set<string>();
  for (const raw of currentFeeds) {
    const sourceFeed = normalized(raw);
    if (!sourceFeed || (!sourceFeed.feedUrl && !sourceFeed.rsshubRoute)) continue;
    currentTransportIdentities.add(identityKeyFor(sourceFeed));
  }

  const merged: AuthorSourceFeedReference[] = [];
  const seenExactKeys = new Set<string>();
  const currentIdentityKeys = new Set<string>();
  for (const raw of currentFeeds) {
    const sourceFeed = normalized(raw);
    if (!sourceFeed) continue;
    const identityKey = identityKeyFor(sourceFeed);
    if (
      !sourceFeed.feedUrl &&
      !sourceFeed.rsshubRoute &&
      (existingTransportByIdentity.has(identityKey) || currentTransportIdentities.has(identityKey))
    ) {
      continue;
    }
    const exactKey = exactKeyFor(sourceFeed);
    if (seenExactKeys.has(exactKey)) continue;
    seenExactKeys.add(exactKey);
    currentIdentityKeys.add(identityKeyFor(sourceFeed));
    merged.push(sourceFeed);
    if (merged.length >= maxCount) return merged;
  }
  for (const raw of existingFeeds) {
    const sourceFeed = normalized(raw);
    if (!sourceFeed) continue;
    if (currentIdentityKeys.has(identityKeyFor(sourceFeed))) continue;
    const exactKey = exactKeyFor(sourceFeed);
    if (seenExactKeys.has(exactKey)) continue;
    seenExactKeys.add(exactKey);
    merged.push(sourceFeed);
    if (merged.length >= maxCount) break;
  }
  return merged;
}

function deepWalkContentKind(typename: string): AuthorContentKind {
  const t = (typename || "").toLowerCase();
  if (/video/.test(t)) return "video";
  if (/podcast|audio/.test(t)) return "podcast";
  // Non-editorial discourse kinds keep their provenance instead of inflating editorial counts.
  if (/discussion/.test(t)) return "discussion";
  if (/qanda|q&a/.test(t)) return "qanda";
  if (/restack|thread/.test(t)) return "excluded_non_article";
  return "article" as const;
}

// Non-bibliographic candidate hosts: commerce/bookstore pages, academic profile systems,
// event/social/profile platforms are NEVER active bibliographic sources. They can carry
// identity evidence, but they must not block completion as open publication archives —
// classification is explicit (excluded_non_bibliographic), never silent dropping.
const NON_BIBLIOGRAPHIC_HOST_PATTERN =
  /(?:^|\.)(?:amazon\.[a-z.]+|amzn\.[a-z.]+|goodreads\.com|interfolio\.com|eventbrite\.[a-z.]+|linkedin\.com|facebook\.com|instagram\.com|tiktok\.com|youtube\.com|youtu\.be|researchgate\.net|academia\.edu|orcid\.org|scholar\.google\.[a-z.]+|patreon\.com|ko-fi\.com|buymeacoffee\.com|gofundme\.com|calendly\.com|linktr\.ee|about\.me|gravatar\.com)$/i;
function isNonBibliographicCandidateHost(host: string): boolean {
  return NON_BIBLIOGRAPHIC_HOST_PATTERN.test(String(host || "").toLowerCase());
}


// Publisher-aware incomplete-cause classification: identical facts must classify identically
// regardless of which surface discovered them. NYT is the canonical case: an official Article
// Search API exists but no key/adapter is configured — HTML 401/403 is credential_missing,
// never a source-side bot limit.
function classifyCorroborationIncompleteCause(publisherDomain: string, failureStatus: number): string {
  if (failureStatus === 403 || failureStatus === 401) {
    return /^(?:www\.)?nytimes\.com$/i.test(publisherDomain || "") ? "credential_missing" : "bot_blocked";
  }
  if (failureStatus === 404 || failureStatus === 410) return "archive_absent_or_adapter_unimplemented";
  return "transient_retry_pending";
}

async function runCrossPlatformEmployerDiscovery(options: {
  bio: string | null;
  displayName: string;
  domain: string;
  deadlineMs?: number | null;
  homepageFinalUrl?: string | null;
  sameAs?: string[];
  appendArticle: (article: ResolvedAuthorArticle) => void;
  seedSourceFeeds: AuthorSourceFeedReference[];
  fetchedPageUrls: string[];
  nextArchiveUrls: string[];
  // Checkpoint consumption for the cross-platform X pass: uid-keyed cursors recovered
  // from the prior record continuation ledger. Without this the non-X-first path
  // restarts truncated X enumerations from page 0 on every revalidation wave and the
  // ledger never drains.
  xResumeCursors?: ReadonlyMap<string, string>;
  xPriorCountedIds?: ReadonlySet<string>;
  // Domain-keyed deep-archive resume cursors recovered from the prior continuation
  // ledger: cross-platform employer deepwalks resume at their exact truncation cursor
  // instead of restarting at page 0 (same acceptance shape as the substack checkpoint).
  deepwalkResumeCursors?: ReadonlyMap<string, string>;
  xTokenByUid?: ReadonlyMap<string, string>;
  deepwalkTokenByDomain?: ReadonlyMap<string, string>;
  consumedLedgerTokens?: Set<string>;
}): Promise<CrossPlatformEvidenceEdge[]> {
  const { bio, displayName, domain, homepageFinalUrl } = options;
  const appendArticle = options.appendArticle;
  const seedSourceFeeds = options.seedSourceFeeds;
  const fetchedPageUrls = options.fetchedPageUrls;
  const nextArchiveUrls = options.nextArchiveUrls;
  const fetchWithTimeoutCrossPlatform = async (url: string, init: Record<string, unknown>) => {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 12000);
    try {
      return await fetch(url, { ...init, signal: controller.signal } as RequestInit);
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
    }
  };
  const crossPlatformEvidence: CrossPlatformEvidenceEdge[] = [];
  // The feed channel description is usually a publication tagline, not the author-written
  // bio carrying employer claims — the closed loop needs the About page text. Fetch it
  // when the resolved bio yields no claims.
  let bioForClaims = bio;
  const initialClaims = bio ? extractEmployerClaims(bio) : [];
  if (initialClaims.length === 0) {
    try {
      const origin = homepageFinalUrl ? new URL(homepageFinalUrl).origin : `https://${domain}`;
      for (const aboutPath of ["/about", "/about/", "/bio"]) {
        const aboutResp = await fetchWithTimeoutCrossPlatform(`${origin}${aboutPath}`, {
          headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)", accept: "text/html" },
        });
        if (!aboutResp?.ok) continue;
        const aboutHtml = await aboutResp.text();
        const aboutText = aboutHtml
          .replace(/<script[\s\S]*?<\/script>/gi, " ")
          .replace(/<style[\s\S]*?<\/style>/gi, " ")
          .replace(/<[^>]+>/g, " ")
          .replace(/&[a-z]+;/gi, " ")
          .replace(/\s+/g, " ")
          .trim()
          .slice(0, 12000);
        if (extractEmployerClaims(aboutText).length > 0) {
          bioForClaims = aboutText;
          break;
        }
      }
    } catch {
      // About-page probe failure fails closed: no claims, no edges.
    }
  }
  if (bioForClaims) {
    const employerClaims = extractEmployerClaims(bioForClaims);
    const publisherCandidates = resolvePublisherCandidates(employerClaims).slice(0, 3);
    for (const candidate of publisherCandidates) {
      if (candidate.domain === domain || candidate.domain.endsWith(`.${domain}`) || domain.endsWith(`.${candidate.domain}`)) continue;
      try {
        const corroborationClassification: { failureStatus: number | null } = { failureStatus: null };
        const corroborationUrl = await corroboratePublisherArchive(candidate, displayName, fetch, corroborationClassification);
        crossPlatformEvidence.push({
          kind: "cross_platform_employer",
          publication: candidate.publication,
          publisher_domain: candidate.domain,
          claim_text: candidate.claim.claimText,
          claim_source: "author_owned_about",
          corroboration_url: corroborationUrl,
          corroborated: corroborationUrl !== null,
          tense: candidate.claim.tense,
          verified_at: new Date().toISOString(),
          ...(!corroborationUrl && corroborationClassification.failureStatus
            ? {
                incomplete_cause: classifyCorroborationIncompleteCause(candidate.domain || "", corroborationClassification.failureStatus),
                corroboration_failure_status: corroborationClassification.failureStatus,
              }
            : {}),
        });
        if (corroborationUrl) {
          // Recall seeding: corroborated publisher archive surfaces become native_rss
          // source feeds so the harvest pipeline picks up cross-platform works. These
          // publisher feeds are typically sliding windows — ledger semantics correctly
          // record partial/window-capped rather than completed.
          seedSourceFeeds.push({
            layer: "native_rss",
            sourceUrl: corroborationUrl,
            feedUrl: null,
            rsshubRoute: null,
          });
          // Tier-2 deep recall: publishers with machine-readable cursor archives are
          // walked directly via capability-dispatched adapters (domain knowledge lives
          // in the adapter module per AGENTS.md D9). Exhaustion requires the adapter's
          // positive cursor-end evidence.
          try {
            const deepWalk = await walkPublisherDeepArchive({
              publisherDomain: candidate.domain,
              archiveUrl: corroborationUrl,
              authorDisplayName: displayName,
              resumeCursor: options.deepwalkResumeCursors?.get(candidate.domain.toLowerCase()) ?? null,
              ...(typeof options.deadlineMs === "number" ? { deadlineMs: options.deadlineMs } : {}),
            })
            if (deepWalk && (deepWalk.exhausted || deepWalk.lastCursor)) {
              // Token invalidation is state-replacement, not attempt-counting: consume the
              // old token only when the walk produced terminal proof (exhaustion) or a
              // replacement cursor. A transient failure with neither must keep the old
              // token or continuation state is permanently lost.
              const consumedToken = options.deepwalkTokenByDomain?.get(candidate.domain.toLowerCase());
              if (consumedToken) options.consumedLedgerTokens?.add(consumedToken);
            }
            if (deepWalk) fetchedPageUrls.push(...deepWalk.fetchedArchivePageUrls);;
            if (deepWalk) {
              for (const work of deepWalk.works) {
                appendArticle({
                  title: work.title,
                  url: work.url,
                  published_at: work.published_at,
                  byline_authors: work.authors,
                  content_kind: deepWalkContentKind((work as { typename?: string }).typename || ""),
                  kind_authoritative: true,
                  source_domain: candidate.domain,
                  evidence_source_url: corroborationUrl,
                });
              }
              const edge = crossPlatformEvidence[crossPlatformEvidence.length - 1];
              edge.recall_work_count = deepWalk.works.length;
              edge.recall_exhausted = deepWalk.exhausted;
              edge.recall_cursor = deepWalk.exhausted ? null : deepWalk.lastCursor;
              edge.recall_failure = deepWalk.failure;
              // Structured proof, never a fabricated URL: adapter-terminal walks record
              // the real corroboration URL; truncated walks become retryable continuation.
              if (deepWalk.exhausted) {
                fetchedPageUrls.push(corroborationUrl);
              } else if (deepWalk.lastCursor) {
                nextArchiveUrls.push(`deepwalk://${deepWalk.adapter}/${candidate.domain}?cursor=${encodeURIComponent(deepWalk.lastCursor)}`);
              } else if (deepWalk.works.length > 0) {
                nextArchiveUrls.push(`deepwalk://${deepWalk.adapter}/${candidate.domain}?resume=unknown`);
              }
            }
          } catch {
            // Deep-recall failure fails closed: the edge stays corroborated but
            // recall fields stay absent, keeping the record partial.
          }
        }
      } catch {
        // Corroboration failure fails closed: no edge, no guess.
      }
    }
  }

  // Bluesky identity pass (author-controlled social evidence): when sameAs links or the
  // resolved profile surface a bsky.app handle whose displayName exactly matches, the bio's
  // employer claims count as social_bio evidence and author-shared external links reveal
  // other-platform candidates (e.g. Substack) as social_post_link candidates. Social posts
  // never enter the bibliography — they are identity evidence only.
  const bskyHandles = new Set<string>();
  for (const link of options.sameAs || []) {
    const m = /bsky\.app\/profile\/([a-z0-9.-]+)/i.exec(link || "");
    if (m) bskyHandles.add(m[1]);
    // Twitter/X handles are candidate-generation hints only: many authors reuse
    // the same handle on Bluesky. The guess is verified strictly below (exact
    // displayName match required) before any evidence edge is written.
    const tw = /(?:twitter\.com|x\.com)\/(@?[A-Za-z0-9_]{2,30})/i.exec(link || "");
    if (tw) bskyHandles.add(`${tw[1].replace(/^@/, "").toLowerCase()}.bsky.social`);
  }
  // Name-slug candidate (e.g. "Constance Grady" -> constancegrady.bsky.social):
  // heuristic candidate generation only; identity proof comes from the verified
  // profile displayName exact match, never from the slug itself.
  const slug = displayName.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
  if (slug.length >= 5) bskyHandles.add(`${slug}.bsky.social`);
  for (const handle of bskyHandles) {
    try {
      const { fetchBlueskyProfile, fetchBlueskyAuthorExternalLinks, extractSubstackCandidates, extractPublisherLinkCandidates } = await import("./author-bluesky-identity");
      const profile = await fetchBlueskyProfile(handle);
      if (!profile) continue;
      const nameMatches = (profile.displayName || "").trim().toLowerCase().replace(/\s+/g, " ")
        === displayName.trim().toLowerCase().replace(/\s+/g, " ");
      if (!nameMatches) continue;
      if (profile.description) {
        const socialClaims = extractEmployerClaims(profile.description);
        for (const claim of socialClaims) {
          for (const candidate of resolvePublisherCandidates([claim]).slice(0, 2)) {
            if (candidate.domain === domain || candidate.domain.endsWith(`.${domain}`) || domain.endsWith(`.${candidate.domain}`)) continue;
            const classification: { failureStatus: number | null } = { failureStatus: null };
            const corroborationUrl = await corroboratePublisherArchive(candidate, displayName, fetch, classification);
            crossPlatformEvidence.push({
              kind: "social_bio",
              publication: candidate.publication,
              publisher_domain: candidate.domain,
              claim_text: claim.claimText,
              claim_source: profile.profileUrl,
              corroboration_url: corroborationUrl,
              corroborated: corroborationUrl !== null,
              tense: claim.tense,
              verified_at: new Date().toISOString(),
              ...(!corroborationUrl && classification.failureStatus
                ? {
                    incomplete_cause: classifyCorroborationIncompleteCause(candidate.domain || "", classification.failureStatus),
                    corroboration_failure_status: classification.failureStatus,
                  }
                : {}),
            });
            if (corroborationUrl) {
              try {
                const deepWalk = await walkPublisherDeepArchive({
                  publisherDomain: candidate.domain,
                  archiveUrl: corroborationUrl,
                  authorDisplayName: displayName,
                  resumeCursor: options.deepwalkResumeCursors?.get(candidate.domain.toLowerCase()) ?? null,
                  ...(typeof options.deadlineMs === "number" ? { deadlineMs: options.deadlineMs } : {}),
                })
                if (deepWalk && (deepWalk.exhausted || deepWalk.lastCursor)) {
                  const consumedToken = options.deepwalkTokenByDomain?.get(candidate.domain.toLowerCase());
                  if (consumedToken) options.consumedLedgerTokens?.add(consumedToken);
                }
            if (deepWalk) fetchedPageUrls.push(...deepWalk.fetchedArchivePageUrls);;
                if (deepWalk) {
                  for (const work of deepWalk.works) {
                    appendArticle({
                      title: work.title,
                      url: work.url,
                      published_at: work.published_at,
                      byline_authors: work.authors,
                      content_kind: deepWalkContentKind((work as { typename?: string }).typename || ""),
                      kind_authoritative: true,
                      source_domain: candidate.domain,
                      evidence_source_url: corroborationUrl,
                    });
                  }
                  const edge = crossPlatformEvidence[crossPlatformEvidence.length - 1];
                  edge.recall_work_count = deepWalk.works.length;
                  edge.recall_exhausted = deepWalk.exhausted;
                  edge.recall_cursor = deepWalk.exhausted ? null : deepWalk.lastCursor;
                  edge.recall_failure = deepWalk.failure;
                  // Structured proof, never a fabricated URL (second site).

                  if (deepWalk.exhausted) {

                    fetchedPageUrls.push(corroborationUrl);

                  } else if (deepWalk.lastCursor) {

                    nextArchiveUrls.push(`deepwalk://${deepWalk.adapter}/${candidate.domain}?cursor=${encodeURIComponent(deepWalk.lastCursor)}`);

                  } else if (deepWalk.works.length > 0) {

                    nextArchiveUrls.push(`deepwalk://${deepWalk.adapter}/${candidate.domain}?resume=unknown`);

                  }
                }
              } catch {
                // fail closed
              }
            }
          }
        }
      }
      // Author-shared external links: other-platform candidates (social_post_link evidence).
      const links = await fetchBlueskyAuthorExternalLinks(handle);
      for (const candidate of extractSubstackCandidates(links).slice(0, 3)) {
        const originMatch = /^(https?:\/\/[a-z0-9-]+\.substack\.com)/i.exec(candidate.url);
        // Apex share links (substack.com/@handle/…) canonicalize to the writer subdomain —
        // the handle IS the subdomain identity, and leaving them on bare substack.com both
        // breaks feed corroboration and creates permanent duplicate open edges.
        const apexShare = /^(https?:\/\/)?(?:www\.)?substack\.com\/@([a-z0-9-]+)/i.exec(candidate.url);
        const substackOrigin = originMatch
          ? originMatch[1]
          : apexShare
            ? `https://${apexShare[2].toLowerCase()}.substack.com`
            : null;
        // Exact-name corroboration: the linked Substack must actually belong to this
        // author (feed channel title/author exact match) — a shared link alone is never
        // proof of ownership.
        let corroboratedFeedUrl: string | null = null;
        if (substackOrigin) {
          try {
            const feedResp = await fetch(`${substackOrigin}/feed`, {
              headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)" },
            });
            if (feedResp.ok) {
              const feedXml = await feedResp.text();
              const normalizedTarget = displayName.trim().toLowerCase().replace(/\s+/g, " ");
              const names = Array.from(feedXml.matchAll(/<(?:dc:creator|author|managingEditor)>(?:<!\[CDATA\[)?([^<\]]+)/g)).map((m) => m[1].trim().toLowerCase().replace(/\s+/g, " "));
              const titleMatch = /<title>(?:<!\[CDATA\[)?([^<\]]+)/.exec(feedXml)?.[1]?.toLowerCase() ?? "";
              if (names.some((n) => n === normalizedTarget) || titleMatch.includes(normalizedTarget)) {
                corroboratedFeedUrl = `${substackOrigin}/feed`;
              }
            }
          } catch {
            // fail closed
          }
        }
        crossPlatformEvidence.push({
          kind: "social_post_link",
          publication: "Substack",
          publisher_domain: substackOrigin ? new URL(substackOrigin).hostname : "substack.com",
          claim_text: candidate.url,
          claim_source: candidate.evidence.postUrl,
          corroboration_url: corroboratedFeedUrl,
          corroborated: corroboratedFeedUrl !== null,
          tense: "unknown",
          verified_at: new Date().toISOString(),
        });
        if (corroboratedFeedUrl) {
          // Recall seeding: the corroborated Substack feed becomes a native_rss source;
          // the harvest pipeline's Substack cursor machinery handles deep recall.
          seedSourceFeeds.push({
            layer: "native_rss",
            sourceUrl: substackOrigin!,
            feedUrl: corroboratedFeedUrl,
            rsshubRoute: null,
          });
          // Direct deep recall: seeding alone misses this enrichment pass (harvest ran
          // earlier), so walk the Substack archive cursor API now and append works.
          try {
            const substackHost = new URL(substackOrigin!).hostname;
            const deep = await discoverSubstackArchiveApiArticles(
              substackOrigin!,
              substackHost,
              null,
              { isPersonalSite: true, authorName: displayName, deadlineMs: options.deadlineMs ?? null },
              null
            );
            for (const article of deep.articles) {
              appendArticle({
                ...article,
                evidence_source_url: article.evidence_source_url || candidate.evidence.postUrl,
              });
            }
            fetchedPageUrls.push(...deep.fetchedUrls);
            const edge = crossPlatformEvidence[crossPlatformEvidence.length - 1];
            edge.recall_work_count = deep.articles.length;
            edge.recall_exhausted = deep.incompleteArchiveUrls.length === 0;
            edge.recall_failure = deep.incompleteArchiveUrls.length === 0 ? "none" : "transient";
          } catch {
            // fail closed — seeding still queued for later waves
          }
        }
      }
      // First-person publisher-link candidates: author-controlled posts linking
      // publisher articles (NYT/New Yorker/...) are cross-platform work candidates.
      // Bibliography entry requires publisher-page exact metadata corroboration.
      const publisherCandidates = extractPublisherLinkCandidates(links).slice(0, 8);
      for (const pub of publisherCandidates) {
        let negativeVerified = false;
        let corroborated = false;
        let failureStatus: number | null = null;
        try {
          const resp = await fetch(pub.url, {
            headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)", accept: "text/html" },
          });
          failureStatus = resp.ok ? null : resp.status;
          if (resp.ok) {
            const html = await resp.text();
            const normalizedTarget = displayName.trim().toLowerCase().replace(/\s+/g, " ");
            const metaAuthor = /<meta[^>]+name=["']author["'][^>]+content=["']([^"']+)["']/i.exec(html)?.[1]
              ?? /<meta[^>]+content=["']([^"']+)["'][^>]+name=["']author["']/i.exec(html)?.[1]
              ?? /<meta[^>]+property=["']article:author["'][^>]+content=["']([^"']+)["']/i.exec(html)?.[1];
            const jsonLdName = /"author"\s*:\s*(?:\[[^\]]*?)?\{[^}]*?"@type"\s*:\s*"Person"[^}]*?"name"\s*:\s*"([^"]+)"/s.exec(html)?.[1]
              ?? /"author"\s*:\s*\{[^}]*?"name"\s*:\s*"([^"]+)"/s.exec(html)?.[1];
            const matches = (value: string | undefined | null) =>
              !!value && value.trim().toLowerCase().replace(/\s+/g, " ") === normalizedTarget;
            corroborated = matches(metaAuthor) || matches(jsonLdName);
            // Negative verification requires a COMPLETE structured author list: a single
            // meta/byline name is often just the first author of a compressed display
            // byline, so mismatch there can only stay open. Only a JSON-LD author array
            // (or publisher archive row-level bylines) that provably enumerates all
            // authors — with the target absent — is a closed negative determination.
            if (!corroborated) {
              // Use the parsed structured author list — never raw HTML regex, which can
              // hit unrelated scripts/escaped text and cannot confirm completeness.
              const structuredNames = extractSignalsFromHtml(html, pub.url, displayName).jsonLdAuthorNames || [];
              if (
                structuredNames.length > 0 &&
                !structuredNames.some((n) => n.trim().toLowerCase().replace(/\s+/g, " ") === normalizedTarget)
              ) {
                negativeVerified = true;
              }
            }
          }
        } catch {
          failureStatus = -1;
        }
        let host = "";
        try {
          host = new URL(pub.url).hostname.replace(/^www\./, "");
        } catch {
          continue;
        }
        // Substack share/short links on the apex host (substack.com/@handle/p-…) redirect
        // to the writer's subdomain — canonicalize before edge creation so the edge lands
        // on the same publisher host as the verified feed instead of a permanent open
        // duplicate on bare substack.com.
        if ((host === "substack.com") && pub.url) {
          const shareMatch = /substack\.com\/@([a-z0-9-]+)/i.exec(pub.url);
          if (shareMatch) host = `${shareMatch[1].toLowerCase()}.substack.com`;
        }
        crossPlatformEvidence.push({
          kind: "social_post_link",
          publication: host,
          publisher_domain: host,
          claim_text: pub.url,
          claim_source: pub.evidence.postUrl,
          corroboration_url: corroborated ? pub.url : null,
          corroborated,
          tense: "unknown",
          verified_at: new Date().toISOString(),
          ...(isNonBibliographicCandidateHost(host) ? { disposition: "excluded_non_bibliographic" } : {}),
          ...(negativeVerified && !corroborated ? { disposition: "negative_verified" } : {}),
          ...(!corroborated && !negativeVerified && failureStatus
            ? {
                incomplete_cause: classifyCorroborationIncompleteCause(host || "", failureStatus),
                corroboration_failure_status: failureStatus > 0 ? failureStatus : undefined,
              }
            : {}),
        });
        if (corroborated) {
          appendArticle({
            title: pub.url,
            url: pub.url,
            published_at: pub.evidence.createdAt,
            byline_authors: [displayName],
            content_kind: "article",
            source_domain: host,
            evidence_source_url: pub.evidence.postUrl,
          });
          // Deep recall: the corroborated article page may expose the author's publisher
          // contributor archive (JSON-LD sameAs) — walk it via capability dispatch.
          try {
            const resp2 = await fetch(pub.url, {
              headers: { "user-agent": "Mozilla/5.0 (compatible; ReaderPod/1.0)", accept: "text/html" },
            });
            if (resp2.ok) {
              const html2 = await resp2.text();
              const jsonLdContributor = /"(?:sameAs|url)"\s*:\s*"(https?:\/\/(?:www\.)?newyorker\.com\/contributors\/[^"?#]+)"/.exec(html2)?.[1] ?? null;
              const hrefContributor = /href="(\/contributors\/[a-z0-9-]+)"/.exec(html2)?.[1];
              const sameAsContributor = jsonLdContributor ?? (hrefContributor ? `https://www.newyorker.com${hrefContributor}` : null);
              if (sameAsContributor) {
                const deepWalk = await walkPublisherDeepArchive({
                  publisherDomain: host,
                  archiveUrl: sameAsContributor,
                  authorDisplayName: displayName,
                  resumeCursor: options.deepwalkResumeCursors?.get(host.toLowerCase()) ?? null,
                  ...(typeof options.deadlineMs === "number" ? { deadlineMs: options.deadlineMs } : {}),
                })
                if (deepWalk && (deepWalk.exhausted || deepWalk.lastCursor)) {
                  const consumedToken = options.deepwalkTokenByDomain?.get(host.toLowerCase());
                  if (consumedToken) options.consumedLedgerTokens?.add(consumedToken);
                }
            if (deepWalk) fetchedPageUrls.push(...deepWalk.fetchedArchivePageUrls);;
                if (deepWalk) {
                  for (const work of deepWalk.works) {
                    appendArticle({
                      title: work.title,
                      url: work.url,
                      published_at: work.published_at,
                      byline_authors: work.authors,
                      content_kind: deepWalkContentKind((work as { typename?: string }).typename || ""),
                      kind_authoritative: true,
                      source_domain: host,
                      evidence_source_url: sameAsContributor,
                    });
                  }
                  const edge = crossPlatformEvidence[crossPlatformEvidence.length - 1];
                  edge.recall_work_count = deepWalk.works.length;
                  edge.recall_exhausted = deepWalk.exhausted;
                  edge.recall_failure = deepWalk.failure;
                }
              }
            }
          } catch {
            // fail closed — single article still corroborated
          }
        }
      }
    } catch {
      // Bluesky evidence failure fails closed.
    }
  }

  // X Articles pass: author-controlled X presence surfaces long-form X articles.
  // uid + official article total resolve from ONE x.com profile HTML fetch
  // (rest_id + user_seed_tweet_count in the same User object); status/article URLs
  // in sameAs are a fallback evidence path. Ordinary tweets never enter the
  // bibliography. An X evidence edge is ALWAYS written — including zero-control
  // completed-empty, incomplete, and uid_resolution_failed — so the states are
  // never indistinguishable from "the pass never ran".
  try {
    const xEvidenceUrls: string[] = [];
    const xProfileHandles: string[] = [];
    for (const link of options.sameAs || []) {
      if (/(?:x\.com|twitter\.com)\/\w+\/(?:status|article)\/\d+/i.test(link || "")) {
        xEvidenceUrls.push(link);
        continue;
      }
      const profileMatch = /(?:x\.com|twitter\.com)\/([A-Za-z0-9_]{1,20})\/?$/i.exec((link || "").trim());
      if (profileMatch && !/^(home|explore|search|settings|i|messages|notifications)$/i.test(profileMatch[1])) {
        xProfileHandles.push(profileMatch[1]);
      }
    }
    const xHandles = new Set<string>();
    for (const h of xProfileHandles) xHandles.add(h);
    if (xHandles.size > 0 || xEvidenceUrls.length > 0) {
      const { resolveXNumericUserId, resolveXNumericUserIdFromProfile, walkXArticles } = await import("./author-x-articles");
      // Prefer profile-HTML resolution: one fetch yields BOTH the numeric uid and the
      // official article total (user_seed_tweet_count) needed for Tier-1 exhaustion.
      let resolved: { userId: string; screenName: string; seedTweetCount: number | null } | null = null;
      let resolutionPath = "none";
      for (const handle of xHandles) {
        const fromProfile = await resolveXNumericUserIdFromProfile(handle);
        if (fromProfile) {
          resolved = fromProfile;
          resolutionPath = "profile_ssr";
          break;
        }
      }
      if (!resolved && xEvidenceUrls.length > 0) {
        const fromStatus = await resolveXNumericUserId(xEvidenceUrls[0]);
        if (fromStatus) {
          resolved = { ...fromStatus, seedTweetCount: null };
          resolutionPath = "status_evidence";
        }
      }
      const xEdgeBase = {
        kind: "cross_platform_employer" as const,
        publication: "X",
        publisher_domain: "x.com",
        claim_source: xEvidenceUrls[0] || (xHandles.size > 0 ? `https://x.com/${[...xHandles][0]}` : ""),
        corroboration_url: resolved ? `https://x.com/${resolved.screenName}` : null,
        tense: "unknown" as const,
        verified_at: new Date().toISOString(),
      };
      if (!resolved) {
        crossPlatformEvidence.push({
          ...xEdgeBase,
          claim_text: "x-articles uid_resolution_failed",
          corroborated: false,
          recall_work_count: 0,
          recall_exhausted: false,
          recall_cursor: null,
          recall_failure: "uid_resolution_failed",
        });
      } else {
        const xAuditRows: Array<Record<string, unknown>> = [];
        const walk = await walkXArticles({
          numericUserId: resolved.userId,
          authorDisplayName: displayName,
          officialArticleTotal: resolved.seedTweetCount,
          auditRows: xAuditRows,
          startCursor: options.xResumeCursors?.get(String(resolved.userId)) ?? null,
          priorCountedIds: options.xPriorCountedIds,
        });
        if (walk.exhausted || walk.lastCursor) {
          const consumedToken = options.xTokenByUid?.get(String(resolved.userId));
          if (consumedToken) options.consumedLedgerTokens?.add(consumedToken);
        }
        let crossXHydrationDropped = 0;
        let crossXAdmittedCount = 0;
        for (const work of walk.works) {
          const workTime = work.published_at ? Date.parse(work.published_at) : 0;
          if (!Number.isFinite(workTime) || workTime < 315532800000) {
            crossXHydrationDropped += 1;
            continue;
          }
          crossXAdmittedCount += 1;
          appendArticle({
            title: work.title,
            url: work.url,
            published_at: work.published_at,
            byline_authors: [displayName],
            content_kind: "x_article",
            source_domain: "x.com",
            evidence_source_url: xEvidenceUrls[0] || `https://x.com/${resolved.screenName}`,
            // Entity provenance persists for audit/dedupe: one article entity may
            // surface through multiple source posts.
            ...(work.x_article_id ? { x_article_id: work.x_article_id, x_article_verified: true } : {}),
            ...(work.x_source_post_id ? { x_source_post_id: work.x_source_post_id } : {}),
          } as ResolvedAuthorArticle);
        }
        crossPlatformEvidence.push({
          ...xEdgeBase,
          claim_text: `x-articles uid:${resolved.userId} official_total:${resolved.seedTweetCount ?? "unknown"} path:${resolutionPath}`,
          corroborated: true,
          recall_work_count: crossXAdmittedCount,
          recall_exhausted: walk.exhausted && crossXHydrationDropped === 0 && resolved.seedTweetCount !== null,
          recall_cursor: walk.lastCursor,
          recall_failure: crossXHydrationDropped > 0
            ? "hydration_incomplete"
            : resolved.seedTweetCount === null && walk.exhausted
              ? "official_total_unavailable"
              : walk.failure === null
                ? "none"
                : walk.failure,
          recall_official_total: resolved.seedTweetCount,
          x_user_id: resolved.userId,
          // High-cardinality truncation must never masquerade as complete: when the
          // walk hits the page cap with a live cursor, the continuation state rides
          // the evidence edge and the global incomplete ledger.
          ...(walk.exhausted || walk.works.length === 0
            ? {}
            : { recall_incomplete_continuation: `x-articles uid:${resolved.userId} cursor:${walk.lastCursor ?? "none"}` }),
        });
        if (!walk.exhausted && walk.lastCursor) {
          nextArchiveUrls.push(`x-articles://id:${resolved.userId}/articles?cursor=${encodeURIComponent(walk.lastCursor)}`);
        }
      }
    }
  } catch {
    // X evidence failure fails closed.
  }

  return crossPlatformEvidence;
}

async function finalizeAndPersistAuthorRecord(
  params: {
    requestedDomain: string;
    requestedAuthor: string;
    requestedHandle?: string | null;
    domain: string;
    displayName: string;
    isPersonalSite: boolean;
    avatarSourceUrl: string | null;
    avatarSource: AuthorAvatarSource;
    avatarLicense: AvatarLicense | null;
    avatarAttribution: string | null;
    feedUrl: string | null;
    profileUrl: string | null;
    rsshubRoute: string | null;
    rsshubRouteSourceUrl?: string | null;
    sourceFeeds?: AuthorSourceFeedReference[];
    bio: string | null;
    sameAs: string[];
    articles: ResolvedAuthorArticle[];
    fetchedPageUrls?: string[];
    nextArchiveUrls?: string[];
    deepDiscoveryCompleted?: boolean;
    /** Whether this enrichment run already consumed cross-web deep discovery budget. */
    deepDiscoveryAttempted?: boolean;
    /** Present when an X identity was enumerated through the articles-only endpoint. */
    xArticleEnumerationComplete?: boolean;
    enrichmentLayer: AuthorEnrichmentLayer;
    enrichmentStatus: AuthorEnrichmentStatus;
    identityConflict: boolean;
    existingAuthorId?: string | null;
    directArticleUrl?: string | null;
    persistToRegistry: boolean;
    crossPlatformEvidence?: CrossPlatformEvidenceEdge[];
    consumedLedgerTokens?: Set<string>;
    // Identity-discovery telemetry: homepage/personal-site discovery outcomes must be
    // explicit record state, never silent absence — a discovery miss and a verified
    // no-homepage are different truths with different revalidation semantics.
    discoveryTelemetry?: Record<string, unknown>;
  },
  env: AuthorResolveEnv | undefined,
  ctx: ExecutionContext | undefined,
  requestUrl?: string | null
): Promise<AuthorResolvePayload> {
  const nowIso = new Date().toISOString();
  const normalizedName = normalizeAuthorKeyName(params.displayName || params.requestedAuthor);

  // Check whether an existing record matches via same_as. Even same-domain hits must pass
  // identity disambiguation because publisher profile links are weak evidence and can be shared
  // by distinct writers; exact-name/strong-evidence cases still resolve deterministically.
  let identityConflict = params.identityConflict;
  const requestedCompositeId = await computeCompositeAuthorId(
    params.requestedDomain || params.domain,
    params.requestedAuthor || params.displayName,
    params.isPersonalSite,
    params.requestedHandle
  );
  const requestedPublisherCompositeId = params.isPersonalSite
    ? await computeCompositeAuthorId(
        params.requestedDomain || params.domain,
        params.requestedAuthor || params.displayName,
        false,
        params.requestedHandle
      )
    : requestedCompositeId;
  const suppliedExistingAuthorId = params.existingAuthorId?.trim() || "";
  let suppliedExistingAuthorIdTrusted = Boolean(
    suppliedExistingAuthorId &&
      (suppliedExistingAuthorId === requestedCompositeId || suppliedExistingAuthorId === requestedPublisherCompositeId)
  );
  if (suppliedExistingAuthorId && !suppliedExistingAuthorIdTrusted && env?.CONTENT_BUCKET) {
    try {
      const object = await env.CONTENT_BUCKET.get(authorRegistryByIdKey(suppliedExistingAuthorId));
      const parsed = object ? ((await object.json()) as Partial<AuthorRegistryRecord> & { alias_of?: string }) : null;
      if (
        parsed &&
        typeof parsed.alias_of !== "string" &&
        typeof parsed.author_id === "string" &&
        parsed.author_id.toLowerCase() === suppliedExistingAuthorId.toLowerCase() &&
        normalizeRegistryDomain(parsed.domain || "") === normalizeRegistryDomain(params.requestedDomain || params.domain)
      ) {
        const requestedNameKey = normalizeAuthorKeyName(params.requestedAuthor || params.displayName);
        const existingNameKey = normalizeAuthorKeyName(parsed.display_name || "");
        suppliedExistingAuthorIdTrusted = !requestedNameKey || !existingNameKey || requestedNameKey === existingNameKey;
      }
    } catch {
      suppliedExistingAuthorIdTrusted = false;
    }
  }
  const trustedExistingAuthorId = suppliedExistingAuthorIdTrusted ? suppliedExistingAuthorId : "";
  let canonicalAuthorId = trustedExistingAuthorId;

  const verifiedInputXIdentityUrls = Array.from(new Set(
    params.articles
      .filter((article) => hasVerifiedXArticleEvidence(article))
      .map((article) => extractXHandleFromAnyUrl(article.url))
      .filter((handle): handle is string => Boolean(handle))
      .map((handle) => `https://x.com/${handle}`)
  ));
  const identityLookupSameAs = Array.from(new Set([...params.sameAs, ...verifiedInputXIdentityUrls]));

  if (env?.CONTENT_BUCKET && identityLookupSameAs.length > 0) {
    const sameAsHit = await lookupAuthorRegistry(env, {
      sameAs: identityLookupSameAs,
      authorName: params.displayName,
    });
    if (sameAsHit.hit && sameAsHit.record) {
      const disambig = await disambiguateAuthorIdentityWithJev(
        {
          displayName: params.displayName,
          domain: params.domain,
          isPersonalSite: params.isPersonalSite,
          bio: params.bio,
          sameAs: identityLookupSameAs,
          sampleTitles: params.articles.slice(0, 5).map((a) => a.title),
        },
        {
          displayName: sameAsHit.record.display_name,
          domain: sameAsHit.record.domain,
          isPersonalSite: sameAsHit.record.is_personal_site,
          bio: sameAsHit.record.bio,
          sameAs: sameAsHit.record.same_as,
          sampleTitles: sameAsHit.record.articles.slice(0, 5).map((a) => a.title),
        },
        env
      );
      if (disambig.decision === "same_person") {
        canonicalAuthorId = sameAsHit.record.author_id;
      } else if (disambig.identityConflict) {
        identityConflict = true;
      }
    }
  }

  if (!canonicalAuthorId) {
    canonicalAuthorId = await computeDeterministicAuthorId({
      domain: params.domain,
      authorName: params.displayName || params.requestedAuthor,
      isPersonalSite: params.isPersonalSite,
      sameAs: identityLookupSameAs,
      handle: params.requestedHandle,
    });
  }

  // Compute fallback composite ID so Discover/Extract pre-enrichment links seamlessly alias to canonical ID.
  // A caller-supplied id is not trusted merely because it is present: only server-consistent
  // composite ids or ids of an existing same-domain/same-name record may be canonicalized/aliased.
  const aliasIds: string[] = [];
  const compositeId = requestedCompositeId;
  if (trustedExistingAuthorId && trustedExistingAuthorId !== canonicalAuthorId) {
    aliasIds.push(trustedExistingAuthorId);
  }
  if (compositeId !== canonicalAuthorId && !aliasIds.includes(compositeId)) {
    aliasIds.push(compositeId);
  }
  if (requestedPublisherCompositeId !== canonicalAuthorId && !aliasIds.includes(requestedPublisherCompositeId)) {
    aliasIds.push(requestedPublisherCompositeId);
  }
  if (params.requestedDomain && params.requestedDomain !== params.domain) {
    const domainCompositeId = await computeCompositeAuthorId(
      params.domain,
      params.displayName,
      params.isPersonalSite,
      params.requestedHandle
    );
    if (domainCompositeId !== canonicalAuthorId && !aliasIds.includes(domainCompositeId)) {
      aliasIds.push(domainCompositeId);
    }
  }

  // Merge with every previously persisted representation of this identity before overwriting
  // seed/composite ids with alias pointers. The canonical destination record alone is not enough:
  // a cold-start seed record may hold older archive works that are absent from the destination
  // and from the current single-input refresh.
  let existingRecord: AuthorRegistryRecord | null = null;
  const historicalRecords: AuthorRegistryRecord[] = [];
  const seenHistoricalRecordKeys = new Set<string>();
  const addHistoricalRecord = (record: AuthorRegistryRecord | null | undefined) => {
    if (!record) return;
    const key = `${record.author_id}:${record.domain}:${record.normalized_name || record.display_name}`;
    if (seenHistoricalRecordKeys.has(key)) return;
    seenHistoricalRecordKeys.add(key);
    historicalRecords.push(record);
  };
  if (params.persistToRegistry && env?.CONTENT_BUCKET) {
    const prevLookup = await lookupAuthorRegistry(env, { authorId: canonicalAuthorId });
    if (prevLookup.hit && prevLookup.record) {
      existingRecord = prevLookup.record;
      addHistoricalRecord(existingRecord);
    }
    for (const aliasId of aliasIds) {
      try {
        const object = await env.CONTENT_BUCKET.get(authorRegistryByIdKey(aliasId));
        if (!object) continue;
        const parsed = (await object.json()) as Partial<AuthorRegistryRecord> & { alias_of?: string };
        if (!parsed || typeof parsed.alias_of === "string") continue;
        if (typeof parsed.author_id !== "string" || typeof parsed.domain !== "string") continue;
        if (parsed.author_id.toLowerCase() === canonicalAuthorId.toLowerCase()) continue;
        addHistoricalRecord(parsed as AuthorRegistryRecord);
      } catch {
        // A missing/corrupt pre-alias record must not block the verified refresh.
      }
    }
  }
  const existingArticleInputs = historicalRecords
    .flatMap((record) => Array.isArray(record.articles) ? record.articles : [])
    .slice(0, MAX_PERSISTED_AUTHOR_ARTICLES * 2);
  const existingSourceFeedInputs = historicalRecords
    .flatMap((record) => Array.isArray(record.source_feeds) ? record.source_feeds : []);
  const existingSameAsInputs = historicalRecords
    .flatMap((record) => Array.isArray(record.same_as) ? record.same_as : []);
  const existingFetchedPageUrlInputs = historicalRecords
    .flatMap((record) => Array.isArray(record.fetched_page_urls) ? record.fetched_page_urls : []);
  const consumedTokens = params.consumedLedgerTokens instanceof Set ? params.consumedLedgerTokens : null;
  const existingNextArchiveUrlInputs = historicalRecords
    .flatMap((record) => Array.isArray(record.next_archive_urls) ? record.next_archive_urls : [])
    // Consumed structured continuation tokens must leave the ledger: a resumed walk that
    // reached terminal or emitted a replacement cursor invalidates the original token.
    // Unioning it back in would keep the ledger permanently undrained.
    .filter((entry) => !(consumedTokens && typeof entry === "string" && consumedTokens.has(entry)));

  const cleanOptions = {
    authorName: params.displayName || params.requestedAuthor || null,
    isPersonalSite: params.isPersonalSite,
  };
  const verificationXHandle =
    params.requestedHandle ||
    [...params.sameAs, ...existingSameAsInputs]
      .map((url) => extractXHandleFromAnyUrl(url))
      .find((handle): handle is string => Boolean(handle)) ||
    null;
  const verifiedIncomingArticles = await verifyMixedXWorkItems(params.articles, verificationXHandle);
  const cleanIncomingArticles = verifiedIncomingArticles
    .filter((article) => !isUnverifiedXWork(article) && isCleanAuthorWorkItem(article, cleanOptions))
    .map(normalizeRegistryArticle);
  const verifiedExistingArticles = existingArticleInputs.length
    ? await verifyMixedXWorkItems(existingArticleInputs, verificationXHandle)
    : [];
  const genericallyCleanExistingArticles = verifiedExistingArticles
    .filter((article) => !isUnverifiedXWork(article) && isCleanAuthorWorkItem(article, cleanOptions))
    .map(normalizeRegistryArticle);
  const existingNeedsPrecisionHeal = Boolean(
    existingRecord &&
      (existingRecord.bibliography_precision_version ?? 0) < AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION
  );
  const legacyAttributionHeal = existingNeedsPrecisionHeal
    ? await verifyLegacyRegistryAttribution(
        genericallyCleanExistingArticles,
        {
          authorName: params.displayName || params.requestedAuthor,
          primaryDomain: params.domain,
          bio: params.bio ?? existingRecord?.bio ?? null,
        },
        env
      )
    : {
        articles: genericallyCleanExistingArticles,
        completed: true,
        uncertainCount: 0,
        acceptedCount: 0,
        unevaluatedCount: 0,
      };
  const cleanExistingArticles = legacyAttributionHeal.articles;
  const bibliographyPrecisionVersion = legacyAttributionHeal.completed
    ? AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION
    : (existingRecord?.bibliography_precision_version ?? 0);
  if (existingNeedsPrecisionHeal && legacyAttributionHeal.uncertainCount > 0) {
    capturePostHogEvent(
      env,
      "author_bibliography_precision_heal",
      {
        domain: params.domain,
        author: params.displayName,
        existing_count: genericallyCleanExistingArticles.length,
        uncertain_count: legacyAttributionHeal.uncertainCount,
        accepted_count: legacyAttributionHeal.acceptedCount,
        unevaluated_count: legacyAttributionHeal.unevaluatedCount ?? 0,
        healed_count: cleanExistingArticles.length,
        completed: legacyAttributionHeal.completed,
      },
      ctx
    );
  }

  const mergedArticlesResult = cleanExistingArticles.length
    ? await deduplicateAndMergeArticles(
        cleanIncomingArticles,
        cleanExistingArticles,
        MAX_PERSISTED_AUTHOR_ARTICLES
      )
    : await deduplicateAndMergeArticles([], cleanIncomingArticles, MAX_PERSISTED_AUTHOR_ARTICLES);
  const persistedArticles = mergedArticlesResult.merged;
  const unresolvedDirectArticleUrl = (() => {
    const directUrl = (params.directArticleUrl || existingRecord?.unresolved_direct_article_url || "").trim();
    if (!directUrl) return null;
    if (persistedArticles.some((article) => directArticleUrlMatchesPersistedWork(article, directUrl))) return null;
    return publicUnresolvedDirectArticleUrl(directUrl);
  })();

  const mergedLedgers = mergePaginationLedgers({
    existingFetched: existingFetchedPageUrlInputs,
    incomingFetched: params.fetchedPageUrls,
    existingNext: existingNextArchiveUrlInputs,
    incomingNext: params.nextArchiveUrls,
  });

  const verifiedXIdentityUrls = Array.from(new Set(
    persistedArticles
      .filter((article) => article.x_article_verified === true)
      .map((article) => extractXHandleFromAnyUrl(article.url))
      .filter((handle): handle is string => Boolean(handle))
      .map((handle) => `https://x.com/${handle}`)
  ));
  const mergedSameAs = mergeSameAsWithIdentityRevalidation(
    [...params.sameAs, ...verifiedXIdentityUrls],
    existingSameAsInputs,
    25
  );
  const existingAvatarSource = (existingRecord?.avatar_source || existingRecord?.source || "")
    .trim()
    .toLowerCase();
  const canReuseExistingAvatar = Boolean(
    existingRecord?.avatar_source_url &&
      !isLikelyLogoOrIconImageUrl(existingRecord.avatar_source_url, true) &&
      existingAvatarSource !== "none" &&
      existingAvatarSource !== "multi_author_publication" &&
      (params.isPersonalSite ||
        (existingAvatarSource !== "apple_touch_icon" && existingAvatarSource !== "unavatar_domain"))
  );
  const resolvedAvatarSourceUrl = params.avatarSourceUrl || (canReuseExistingAvatar ? existingRecord?.avatar_source_url || null : null);
  const resolvedAvatarSource =
    params.avatarSourceUrl || !canReuseExistingAvatar
      ? params.avatarSource
      : existingRecord?.avatar_source || params.avatarSource;
  const resolvedAvatarLicense = params.avatarLicense ?? existingRecord?.avatar_license ?? null;
  const resolvedAvatarAttribution = params.avatarAttribution ?? existingRecord?.avatar_attribution ?? null;
  const candidateFeedUrl = params.feedUrl ?? existingRecord?.feed_url ?? null;
  const candidateRsshubRoute = params.rsshubRoute ?? existingRecord?.rsshub_route ?? null;
  const subscriptionRefs = resolvePersistedAuthorSubscriptionReferences(candidateFeedUrl, candidateRsshubRoute);
  const resolvedFeedUrl = subscriptionRefs.feedUrl;
  const resolvedProfileUrl = params.profileUrl ?? existingRecord?.profile_url ?? null;
  const resolvedRsshubRoute = subscriptionRefs.rsshubRoute;
  const verifiedExistingSourceFeeds = existingSourceFeedInputs.filter((sourceFeed) =>
    authorSourceFeedHasVerifiedWork(sourceFeed, existingArticleInputs)
  );
  const mergedSourceFeeds = mergeAuthorSourceFeedReferences(
    params.sourceFeeds || [],
    verifiedExistingSourceFeeds
  );
  const resolvedBio = params.bio ?? existingRecord?.bio ?? null;

  // Mirror portrait to R2 (`authors/avatars/<sha256>.<ext>`) with magic-byte, Content-Type & <=2MB validation
  let avatarR2Key: string | null =
    resolvedAvatarSourceUrl && existingRecord?.avatar_source_url === resolvedAvatarSourceUrl
      ? existingRecord.avatar_r2_key || null
      : null;
  if (!avatarR2Key && resolvedAvatarSourceUrl && env?.CONTENT_BUCKET) {
    const mirrored = await mirrorAuthorAvatarToR2(env, resolvedAvatarSourceUrl);
    if (mirrored.mirrored && mirrored.r2Key) {
      avatarR2Key = mirrored.r2Key;
    } else if (mirrored.reason && mirrored.reason !== "no_bucket") {
      capturePostHogEvent(
        env,
        "author_avatar_fetch_failed",
        {
          domain: params.domain,
          stage: "r2_avatar_mirror",
          candidate_url: resolvedAvatarSourceUrl,
          reason: mirrored.reason,
        },
        ctx
      );
    }
  }

  // Positive bibliographic closure, hoisted: the same structured per-source invariant
  // that decides enrichment_status also terminates pagination. A completed/closed record
  // must never emit hasMore=true at the exact cache frontier — closure is closure
  // regardless of volume.
  const closureEdges = Array.isArray(params.crossPlatformEvidence) ? params.crossPlatformEvidence : [];
  const closureLedgerDrained = mergedLedgers.nextArchiveUrls.length === 0;
  const closureHasOpenEdge = closureEdges.some((edge) => {
    if (!edge || typeof edge !== "object") return false;
    const cause = typeof edge.incomplete_cause === "string" ? edge.incomplete_cause : "";
    if (cause === "structurally_unsupported") return false;
    const edgeDisposition = (edge as { disposition?: string }).disposition;
    if (edgeDisposition === "negative_verified" || edgeDisposition === "excluded_non_bibliographic") return false;
    if (edge.corroborated === false) return true;
    if (cause) return true;
    // An corroborated bibliographic source whose recall was never positively exhausted
    // is an ACTIVE open source — absence of evidence is not evidence of exhaustion.
    // Only positive exhaustion (including zero-work positive-empty) closes it.
    if (edge.recall_exhausted !== true) return true;
    return false;
  });
  // Positive closure evidence is strictly per-source structured state: archive-walk
  // exhaustion edges, official-total enumeration, or machine-readable cursor/pagination
  // terminal proof. deepDiscoveryCompleted (Firecrawl/cross-web search success) is
  // discovery-progress only — it can never prove bibliographic exhaustion, since a
  // sliding latest-N feed plus a successful search would otherwise masquerade as complete.
  // Per-source closure model: positive evidence is scoped to the PRIMARY bibliographic
  // source (the author's own feed/archive host) and can never leak across platforms. An
  // exhausted X edge does not prove a personal blog's sliding RSS is exhaustive — each
  // active source closes on its own evidence or stays open.
  // Primary-source positive evidence:
  //  - the machine-readable archive API / pagination of the primary publication was
  //    walked to terminal (cursor/page evidence in the fetched ledger), or
  //  - the primary-domain edge itself exhausted (X numeric enumeration on x.com seeds,
  //    primary publisher deep-archive walk with recall_exhausted), or
  //  - positive-zero: an exhausted edge on the primary domain with zero works.
  const primaryDomainEvidence = closureEdges.some((edge) => {
    if (!edge || edge.recall_exhausted !== true) return false;
    const edgeDomain = String(edge.publisher_domain || "").toLowerCase();
    const primary = String(params.domain || "").toLowerCase();
    return edgeDomain === primary || edgeDomain.endsWith(`.${primary}`) || primary.endsWith(`.${edgeDomain}`);
  });
  // Host-scoped primary evidence: ledger URLs only count toward PRIMARY closure when
  // their host matches the primary source identity (seed domain, its subdomains, or the
  // substack multi-tenant host family of the seed). A cross-platform Substack archive
  // walk must never close a personal blog's primary source.
  const primaryHost = String(params.domain || "").toLowerCase();
  const ledgerUrlMatchesPrimary = (url: string): boolean => {
    let host = "";
    try {
      host = new URL(url).hostname.toLowerCase();
    } catch {
      return false;
    }
    if (!host || !primaryHost) return false;
    // Exact source identity only: the host must be the primary host itself or a direct
    // subdomain/superdomain pair. The substack multi-tenant family is deliberately NOT
    // transitive — aaronrupar.substack.com and otherwriter.substack.com are distinct
    // bibliographic sources, so family-level matching would reintroduce cross-source
    // pollution. Custom-domain/subdomain alias pairs fail closed (honest incomplete)
    // rather than risk cross-contamination.
    return host === primaryHost || host.endsWith(`.${primaryHost}`) || primaryHost.endsWith(`.${host}`);
  };
  const walkedPrimaryArchiveApi = mergedLedgers.fetchedPageUrls.some((url) =>
    ledgerUrlMatchesPrimary(url) &&
    (/\/wp-json\/wp\/v2\/posts|\/ghost\/api\/content\/posts|\/api\/v1\/archive/.test(url) ||
      /[?&]paged=[2-9]|\/(?:feed|rss)\/page\/[2-9]/.test(url))
  );
  const closurePositiveEvidence = primaryDomainEvidence || walkedPrimaryArchiveApi;
  const positiveBibliographicClosure =
    closureLedgerDrained && !closureHasOpenEdge && closurePositiveEvidence;

  const record: AuthorRegistryRecord = {
    schema_version: 2,
    author_id: canonicalAuthorId,
    domain: params.domain,
    display_name: params.displayName,
    normalized_name: normalizedName,
    is_personal_site: params.isPersonalSite,
    avatar_source_url: resolvedAvatarSourceUrl,
    avatar_r2_key: avatarR2Key,
    avatar_source: resolvedAvatarSource,
    avatar_license: resolvedAvatarLicense,
    avatar_attribution: resolvedAvatarAttribution,
    feed_url: resolvedFeedUrl,
    profile_url: resolvedProfileUrl,
    rsshub_route: resolvedRsshubRoute,
    source_feeds: mergedSourceFeeds,
    bio: resolvedBio,
    same_as: mergedSameAs,
    ...(params.crossPlatformEvidence && params.crossPlatformEvidence.length > 0
      ? {
          cross_platform_evidence: (() => {
            // Dedupe edges per bibliographic source identity (publisher domain), NOT per
            // evidence kind: the same platform corroborated through employer claims,
            // social bios, and primary dispatch is ONE bibliographic source. Splitting by
            // kind leaves weak/open duplicates that would re-block closure even after the
            // strongest edge exhausted the source. Keep the strongest version and merge
            // the provenance claim kinds onto it.
            const byPublisher = new Map();
            for (const edge of params.crossPlatformEvidence) {
              if (!edge || typeof edge !== "object") continue;
              const key = String(edge.publisher_domain || "").toLowerCase() || `${edge.kind}|unknown`;
              const existing = byPublisher.get(key);
              if (!existing) {
                byPublisher.set(key, edge);
                continue;
              }
              const rank = (e: (typeof params.crossPlatformEvidence)[number]) =>
                (e.corroborated === true ? 4 : 0) +
                (e.recall_exhausted === true ? 2 : 0) +
                (e.disposition === "negative_verified" ? 2 : 0) +
                (e.incomplete_cause ? 0 : 1);
              if (rank(edge) >= rank(existing)) byPublisher.set(key, edge);
            }
            return Array.from(byPublisher.values());
          })(),
        }
      : {}),
    articles: persistedArticles,
    article_count: persistedArticles.length,
    ...(params.discoveryTelemetry ? { discovery_telemetry: params.discoveryTelemetry } : {}),
    fetched_page_urls: mergedLedgers.fetchedPageUrls,
    next_archive_urls: mergedLedgers.nextArchiveUrls,
    bibliography_discovery_version: AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION,
    bibliography_precision_version: bibliographyPrecisionVersion,
    ...(params.xArticleEnumerationComplete !== undefined
      ? { x_articles_enumeration_complete: params.xArticleEnumerationComplete }
      : {}),
    ...(unresolvedDirectArticleUrl ? { unresolved_direct_article_url: unresolvedDirectArticleUrl } : {}),
    bibliography_exhausted:
      positiveBibliographicClosure ||
      (mergedLedgers.nextArchiveUrls.length === 0 &&
      countEditorialBibliographyWorks(persistedArticles) < MIN_SUFFICIENT_ARTICLES &&
      params.deepDiscoveryCompleted === true &&
      persistedArticles.some((article) => {
        const kind = normalizeAuthorContentKind(article.content_kind, {
          url: article.url,
          title: article.title,
          audioUrl: article.audio_url,
        });
        return kind === "article" || kind === "newsletter" || kind === "x_article";
      }) &&
      didFetchPrimaryBibliographySource({
        domain: params.domain,
        feedUrl: resolvedFeedUrl,
        profileUrl: resolvedProfileUrl,
        rsshubRoute: resolvedRsshubRoute,
        rsshubRouteSourceUrl: params.rsshubRouteSourceUrl,
        fetchedPageUrls: mergedLedgers.fetchedPageUrls,
      })),
    ...(params.deepDiscoveryAttempted === true
      ? {
          bibliography_continuation_article_count: persistedArticles.length,
          bibliography_continuation_attempted_at: nowIso,
        }
      : {}),
    source: resolvedAvatarSource,
    enrichment_layer: params.enrichmentLayer,
    enrichment_status: (() => {
      // Single-point positive-exhaustion invariant: "completed" is only meaningful when
      // recall carries positive evidence of completeness — a machine-readable archive API
      // (WP REST, Ghost content, Substack cursor) was actually walked, or deep discovery
      // completed. A sliding-window feed without pagination can never prove exhaustion no
      // matter how many items it happens to contain, so completed downgrades to partial.
      // Positive exhaustion outranks the shallow-count heuristic: a 0/1/2-work author
      // whose active sources are all positively exhausted (or negative-verified) IS
      // completed — the count threshold only triggers further discovery, it can never
      // override positive evidence of exhaustion (X zero-control, single-essay authors).
      const inputStatus = params.enrichmentStatus;
      // The positive-exhaustion invariant is computed once (hoisted) so pagination
      // termination and enrichment status share identical closure semantics.
      const positiveExhaustion = positiveBibliographicClosure;
      if (!positiveExhaustion) return inputStatus === "completed" ? "partial" : inputStatus;
      return "completed";
    })(),
    ...((() => {
      const walkedCursorApi = mergedLedgers.fetchedPageUrls.some((url) =>
        /\/wp-json\/wp\/v2\/posts|\/ghost\/api\/content\/posts|\/api\/v1\/archive/.test(url)
      );
      const walkedPagination = mergedLedgers.fetchedPageUrls.some((url) =>
        /[?&]paged=[2-9]|\/(?:feed|rss)\/page\/[2-9]/.test(url)
      );
      const evidence = mergedLedgers.nextArchiveUrls.length === 0
        ? closureEdges.some((edge) => edge && edge.recall_exhausted === true)
          ? "structured_source_closure"
          : walkedCursorApi
            ? "cursor_or_official_api_exhausted"
            : walkedPagination
              ? "final_page_reached"
              : null
        : null;
      return evidence ? { exhaustion_evidence: evidence } : {};
    })()),
    identity_conflict: identityConflict,
    cached_at: nowIso,
    updated_at: nowIso,
  };

  if (params.persistToRegistry && env?.CONTENT_BUCKET) {
    const extraCompositeKeys: Array<{ domain: string; authorName: string }> = [];
    if (params.requestedDomain && params.requestedAuthor) {
      extraCompositeKeys.push({
        domain: params.requestedDomain,
        authorName: params.requestedAuthor,
      });
    }
    if (params.requestedHandle) {
      extraCompositeKeys.push({
        domain: params.requestedDomain || params.domain,
        authorName: params.requestedHandle,
      });
    }
    // Canonical cross-seed identity: corroborated cross-platform edges are deterministic
    // proof this natural person publishes on those domains. Writing alias composite keys
    // for each corroborated edge domain makes a later independent seed on any of those
    // surfaces resolve to THIS canonical record at lookup time instead of minting a
    // duplicate author_id for the same person.
    const normalizedCanonicalName = (params.displayName || params.requestedAuthor || "").trim();
    if (normalizedCanonicalName && Array.isArray(params.crossPlatformEvidence)) {
      const seedDomainLower = (params.requestedDomain || params.domain || "").toLowerCase();
      for (const edge of params.crossPlatformEvidence) {
        if (!edge || edge.corroborated !== true) continue;
        const edgeDomain = String(edge.publisher_domain || "").toLowerCase();
        if (!edgeDomain || edgeDomain === seedDomainLower) continue;
        if ((edge as { disposition?: string }).disposition === "excluded_non_bibliographic") continue;
        extraCompositeKeys.push({ domain: edgeDomain, authorName: normalizedCanonicalName });
      }
    }
    await saveAuthorRegistryRecord(env, record, {
      ctx,
      extraCompositeKeys,
      aliasAuthorIds: aliasIds,
    });
  }

  const payload = formatRegistryRecordAsPayload(record, {
    requestUrl,
    env,
    fromCache: false,
    staleWhileRevalidate: false,
  });

  if (params.persistToRegistry) {
    scheduleDjangoAuthorSync(env, record, {
      ctx,
      publicAvatarUrl: payload.avatar_url,
    });
  }

  return payload;
}

// ============================================================================
// Pipeline Branches: X Author, Multi-Author Writer, Verified Personal Site
// ============================================================================

function didFirecrawlDeepSearchSucceed(fc: {
  endpointsUsed: ReadonlyArray<"search" | "scrape" | "map" | "batch_scrape" | "crawl" | "monitor">;
  errors: string[];
  attributionIncomplete?: boolean;
  targetedBibliographySearchCompleted?: boolean;
  targetedBibliographyQueriesCompleted?: boolean;
}): boolean {
  if (fc.attributionIncomplete === true) return false;
  if (fc.targetedBibliographyQueriesCompleted === false) return false;
  if (fc.targetedBibliographySearchCompleted === false) return false;
  return fc.endpointsUsed.includes("search") && !fc.errors.some((error) => error.startsWith("search:"));
}

export function resolveXBioWebsiteIdentity(rawUrl: string | null | undefined): {
  websiteUrl: string | null;
  domain: string | null;
  isPersonalHomepage: boolean;
} {
  const websiteUrl = canonicalizeIdentityUrl(rawUrl);
  if (!websiteUrl) return { websiteUrl: null, domain: null, isPersonalHomepage: false };
  const domain = normalizeDomain(null, websiteUrl);
  if (!domain || isXHost(domain) || isMultiTenantUgcHost(domain)) {
    return { websiteUrl, domain: null, isPersonalHomepage: false };
  }
  let isRoot = false;
  try {
    isRoot = new URL(websiteUrl).pathname.replace(/\/+$/, "") === "";
  } catch {
    isRoot = false;
  }
  return { websiteUrl, domain, isPersonalHomepage: isRoot };
}

function seedFeedProfileCandidates(feedUrl: string): string[] {
  try {
    const url = new URL(feedUrl);
    const candidates = new Set<string>([`${url.origin}/`]);
    const mediumProfile = /^\/feed\/(@[A-Za-z0-9_]+)\/?$/i.exec(url.pathname);
    if (mediumProfile) candidates.add(`${url.origin}/${mediumProfile[1]}`);
    if (/^\/feed\/?$/i.test(url.pathname)) candidates.add(`${url.origin}/`);
    return Array.from(candidates)
      .map((candidate) => canonicalizeIdentityUrl(candidate))
      .filter((candidate): candidate is string => Boolean(candidate));
  } catch {
    return [];
  }
}

function seedFeedProvesXOwnership(
  feedUrl: string,
  xWebsite: { websiteUrl: string | null; domain: string | null }
): boolean {
  try {
    const feedHost = normalizeRegistryDomain(new URL(feedUrl).hostname);
    const websiteDomain = normalizeRegistryDomain(xWebsite.domain || "");
    // For a non-UGC domain linked from the X profile, domain control itself is strong
    // ownership evidence even when the bio points to a subpage rather than the root.
    if (feedHost && websiteDomain && (feedHost === websiteDomain || feedHost.endsWith(`.${websiteDomain}`))) {
      return true;
    }
    const bioUrl = canonicalizeIdentityUrl(xWebsite.websiteUrl || "");
    if (!bioUrl) return false;
    // Multi-tenant platforms are not domain-controlled, so require the X bio link to match the
    // author profile/publication represented by the feed rather than merely the platform host.
    return seedFeedProfileCandidates(feedUrl).some((candidate) => candidate === bioUrl);
  } catch {
    return false;
  }
}

async function enrichXAuthor(
  params: {
    deadlineMs?: number | null;
    rawAuthor: string;
    rawHandle: string | null;
    rawArticleUrl: string | null;
    existingAuthorId?: string | null;
    consumedLedgerTokens?: Set<string>;
    xTokenByUid?: ReadonlyMap<string, string>;
    xPriorCountedIds?: ReadonlySet<string>;
    seedFeedUrl?: string | null;
    seedFeedUrls?: ReadonlyArray<string> | null;
    seedArticleUrls?: ReadonlyArray<string> | null;
    substackResumeCursor?: string | null;
  },
  env?: AuthorResolveEnv,
  ctx?: ExecutionContext,
  requestUrl?: string | null
): Promise<AuthorResolvePayload> {
  const inlineHandleMatch = params.rawAuthor.match(/@([A-Za-z0-9_]{1,15})\b/);
  let handle =
    normalizeTwitterHandle(params.rawHandle) ||
    (params.rawArticleUrl ? extractXHandleFromAnyUrl(params.rawArticleUrl) : null) ||
    (inlineHandleMatch?.[1] ? normalizeTwitterHandle(inlineHandleMatch[1]) : null);

  const cleanedAuthor = params.rawAuthor.replace(/\s*\(@[A-Za-z0-9_]{1,15}\)\s*$/i, "").trim();

  if (!handle && !cleanedAuthor) {
    return finalizeAndPersistAuthorRecord(
      {
        requestedDomain: "x.com",
        requestedAuthor: "",
        domain: "x.com",
        displayName: "x.com",
        isPersonalSite: false,
        avatarSourceUrl: null,
        avatarSource: "multi_author_publication",
        avatarLicense: null,
        avatarAttribution: null,
        feedUrl: null,
        profileUrl: null,
        rsshubRoute: null,
        bio: null,
        sameAs: [],
        articles: [],
        enrichmentLayer: "none",
        enrichmentStatus: "partial",
        identityConflict: false,
        persistToRegistry: false,
      },
      env,
      ctx,
      requestUrl
    );
  }

  const fxUser: FxTwitterUser | null = handle ? await fetchFxTwitterUser(handle) : null;
  const xWebsite = resolveXBioWebsiteIdentity(fxUser?.websiteUrl);
  let personalDomain = xWebsite.isPersonalHomepage ? xWebsite.domain : null;

  const displayName = fxUser?.name || cleanedAuthor || (handle ? `@${handle}` : "x.com");
  let avatarUrl: string | null = fxUser?.avatarUrl || null;
  let source: AuthorAvatarSource = avatarUrl ? "fxtwitter_profile" : "none";
  let bio: string | null = fxUser?.description || null;
  let feedUrl: string | null = null;
  let rsshubRoute: string | null = null;
  let layer1Kind: "rsshub" | "native_rss" | "none" = "none";
  let layer1SourceFeeds: AuthorSourceFeedReference[] = [];

  const sameAs = new Set<string>();
  if (handle) sameAs.add(`https://x.com/${handle}`);
  if (xWebsite.websiteUrl) sameAs.add(xWebsite.websiteUrl);

  const { articles, append: appendArticle } = createArticleAppender(MAX_RESOLVED_ARTICLES, {
    authorName: displayName,
    isPersonalSite: true,
  });
  const fetchedPageUrls: string[] = [];
  const nextArchiveUrls: string[] = [];
  let xArticleEnumerationComplete = false;
  const xClosureEdges: Array<Record<string, unknown>> = [];
  let xUidResolutionOutcome = "not_attempted";
  let ssrIdentityRef: { userId: string; screenName: string; seedTweetCount: number | null; bioWebsiteUrl: string | null } | null = null;
  const podcastPromise =
    !looksLikePublicationName(displayName, "x.com")
      ? fetchFreePodcastEpisodesForAuthor(displayName)
      : Promise.resolve([]);

  // Layer 1a: RSSHub (if configured) + Public X Articles + R2 Discover Catalog + FxTwitter status article
  if (handle) {
    const [l1X, publicXResult, catalogXArticles, sourceXArticle] = await Promise.all([
      discoverAuthorViaLayer1(
        {
          domain: "x.com",
          authorName: displayName,
          isPersonalSite: false,
          handle,
          profileUrl: `https://x.com/${handle}`,
          sameAs: Array.from(sameAs),
        },
        env
      ),
      fetchPublicXAuthorArticles(handle, displayName, params.deadlineMs ?? null),
      fetchR2CatalogArticlesForAuthor(env, { xHandle: handle }),
      fetchFxTwitterStatusArticle(params.rawArticleUrl, handle),
    ]);

    layer1SourceFeeds = l1X.sourceFeeds || [];
    xArticleEnumerationComplete = publicXResult.enumerationComplete;

    if (l1X.layer !== "none") {
      layer1Kind = l1X.layer;
      rsshubRoute = l1X.rsshubRoute;
      if (!feedUrl && l1X.feedUrl) feedUrl = l1X.feedUrl;
      if (l1X.feedUrl) fetchedPageUrls.push(l1X.feedUrl);
      if (!avatarUrl && l1X.avatarUrl) {
        avatarUrl = l1X.avatarUrl;
        source = l1X.layer === "rsshub" ? "rsshub_feed" : "native_rss_feed";
      }
      if (!bio && l1X.bio) bio = l1X.bio;
    }

    if (!avatarUrl && publicXResult.avatarUrl) {
      avatarUrl = publicXResult.avatarUrl;
      source = "fxtwitter_profile";
    }
    for (const a of publicXResult.articles) {
      if (
        isArticleStrictlyForXAuthor(
          a.url,
          a.title,
          displayName,
          handle,
          displayName,
          personalDomain,
          hasVerifiedXArticleEvidence(a)
        )
      ) {
        appendArticle(a);
      }
    }

    // The X social timeline is only a controlled discovery input. External links found in
    // posts/cards must independently carry exact structured authorship evidence before they
    // can enter the bibliography; ordinary posts, reposts, event links, and mentions cannot.
    const xExternalLinkCandidates = await fetchPublicXExternalLinkCandidates(handle, 4, 12);
    await Promise.all(
      xExternalLinkCandidates.map(async (candidate) => {
        const verified = await fetchExactStructuredAuthorArticle(
          candidate.url,
          displayName,
          personalDomain || "x.com",
          candidate.provenanceUrl
        );
        if (verified) appendArticle(verified);
      })
    );

    // Numeric-id X Articles enumeration (Tier-1): handle routes are publicly dead, so the
    // walk resolves rest_id + user_seed_tweet_count from the x.com profile SSR in one fetch
    // and enumerates the numeric-id articles endpoint with exact row-level verification.
    try {
      const { resolveXNumericUserIdFromProfile, walkXArticles } = await import("./author-x-articles");
      // Layered identity resolution: the numeric uid is available from the FxTwitter user
      // payload (already fetched for bio/website), so a flaky x.com SSR profile fetch can
      // never vanish the entire enumeration. The SSR layer now only contributes the
      // official user_seed_tweet_count; its failure degrades to official_total_unavailable
      // (explicit incomplete), never silent absence.
      ssrIdentityRef = await resolveXNumericUserIdFromProfile(handle);
      const ssrIdentity = ssrIdentityRef;
      // SSR bio-link fallback: when the FxTwitter user payload failed, the x.com SSR User
      // object (already fetched for uid/official total) still carries the bio website.
      if (!xWebsite.websiteUrl && ssrIdentity?.bioWebsiteUrl) {
        const ssrBio = resolveXBioWebsiteIdentity(ssrIdentity.bioWebsiteUrl);
        if (ssrBio.websiteUrl) {
          xWebsite.websiteUrl = ssrBio.websiteUrl;
          xWebsite.domain = xWebsite.domain || ssrBio.domain;
          if (!personalDomain && ssrBio.isPersonalHomepage) personalDomain = ssrBio.domain;
        }
      }
      const resolvedUid = fxUser?.numericUserId || ssrIdentity?.userId || null;
      const officialSeedCount = ssrIdentity?.seedTweetCount ?? null;
      const xIdentity = resolvedUid
        ? { userId: resolvedUid, screenName: ssrIdentity?.screenName || fxUser?.screenName || handle, seedTweetCount: officialSeedCount }
        : null;
      xUidResolutionOutcome = resolvedUid
        ? ssrIdentity
          ? "ok_layered"
          : "ok_fxtwitter_uid_official_total_unavailable"
        : "x_uid_resolution_failed";
      if (!xIdentity) {
        // uid resolution failure must be explicit record state: an open edge with the
        // failure cause keeps the X bibliographic source honestly incomplete and
        // revalidation-eligible, never silently absent.
        xClosureEdges.push({
          kind: "cross_platform_employer",
          publication: "X",
          publisher_domain: "x.com",
          claim_text: `https://x.com/${handle}`,
          claim_source: "x_numeric_articles_enumeration",
          corroboration_url: `https://x.com/${handle}`,
          corroborated: true,
          tense: "current",
          verified_at: new Date().toISOString(),
          recall_work_count: 0,
          recall_exhausted: false,
          recall_failure: "x_uid_resolution_failed",
        });
      }
      if (xIdentity) {
        // Checkpoint consumption: a persisted x-articles continuation cursor means the
        // prior wave truncated mid-enumeration — resume AT that cursor instead of
        // restarting from page 0 (same acceptance shape as the substack checkpoint proof).
        let xResumeCursor: string | null = null;
        let xResumeTokenExact: string | null = null;
        const xPriorCountedIds = new Set<string>();
        try {
          const prior = env?.CONTENT_BUCKET
            ? (await lookupAuthorRegistry(env, { authorName: displayName, handle, domain: "x.com" })).record
            : null;
          // Resumed walks see only the tail beyond the checkpoint: count-correctness proof
          // needs the union of already-persisted verified entity ids + newly walked keys.
          for (const row of Array.isArray(prior?.articles) ? prior.articles : []) {
            const entityId = (row as { x_article_id?: string }).x_article_id;
            if ((row as { x_article_verified?: boolean }).x_article_verified === true && typeof entityId === "string" && entityId) {
              xPriorCountedIds.add(entityId);
            }
          }
          const ledger = Array.isArray(prior?.next_archive_urls) ? prior.next_archive_urls : [];
          for (const entry of ledger) {
            if (typeof entry !== "string") continue;
            const m = new RegExp(`^x-articles://id:${xIdentity.userId}/articles\\?cursor=(.+)$`).exec(entry);
            if (m) {
              xResumeCursor = decodeURIComponent(m[1]);
              xResumeTokenExact = entry;
              break;
            }
          }
        } catch {
          xResumeCursor = null;
        }
        for (const id of params.xPriorCountedIds ?? []) xPriorCountedIds.add(id);
        const xWalk = await walkXArticles({
          numericUserId: xIdentity.userId,
          authorDisplayName: displayName,
          officialArticleTotal: xIdentity.seedTweetCount,
          startCursor: xResumeCursor,
          priorCountedIds: xPriorCountedIds,
        });
        let xHydrationDropped = 0;
        let xAdmittedCount = 0;
        for (const work of xWalk.works) {
          // Metadata integrity invariant: an X Article row with a missing/epoch date is
          // false metadata, never a permissible approximation. FxTwitter rows carry
          // created_at; a walk row lacking a valid date is a hydration failure and the
          // row must not persist as-if-dated.
          const workTime = work.published_at ? Date.parse(work.published_at) : 0;
          if (!Number.isFinite(workTime) || workTime < 315532800000) {
            xHydrationDropped += 1;
            continue;
          }
          xAdmittedCount += 1;
          appendArticle({
            title: work.title,
            url: work.url,
            published_at: work.published_at,
            byline_authors: [displayName],
            content_kind: "x_article",
            source_domain: "x.com",
            evidence_source_url: `https://x.com/${xIdentity.screenName}`,
            summary: null,
            source_name: "X",
            cover_image_url: null,
            audio_url: null,
            author_name: displayName,
            ...(work.x_article_id ? { x_article_id: work.x_article_id, x_article_verified: true } : {}),
            ...(work.x_source_post_id ? { x_source_post_id: work.x_source_post_id } : {}),
          } as ResolvedAuthorArticle);
        }
        if (xResumeTokenExact && (xWalk.exhausted || xWalk.lastCursor) && params.consumedLedgerTokens instanceof Set) {
          params.consumedLedgerTokens.add(xResumeTokenExact);
        }
        // Closure counts only rows actually admitted/persisted: a hydration failure that
        // dropped walk rows means recall is unproven even when traversal reached its end.
        // official-total closure can never be claimed on rows that failed to persist.
        const xHydrationIncomplete = xHydrationDropped > 0;
        // Positive exhaustion requires the official total: when the SSR layer failed and
        // user_seed_tweet_count is unavailable, cursor-end traversal alone is never
        // count-correctness proof — the source stays explicitly incomplete.
        const xEffectiveExhausted = xWalk.exhausted && !xHydrationIncomplete && xIdentity.seedTweetCount !== null;
        if (xIdentity.seedTweetCount !== null && xEffectiveExhausted) {
          xArticleEnumerationComplete = true;
        }
        if (!xWalk.exhausted && xWalk.lastCursor) {
          nextArchiveUrls.push(`x-articles://id:${xIdentity.userId}/articles?cursor=${encodeURIComponent(xWalk.lastCursor)}`);
        }
        // Structured closure state: the numeric enumeration IS a bibliographic source with
        // its own exhaustion semantics (Tier-1 official total). Without this edge the
        // completion invariant can never prove closure for X-first authors — including the
        // official-total-zero positive control.
        xClosureEdges.push({
          kind: "cross_platform_employer",
          publication: "X",
          publisher_domain: "x.com",
          claim_text: `https://x.com/${xIdentity.screenName}`,
          claim_source: "x_numeric_articles_enumeration",
          corroboration_url: `https://x.com/${xIdentity.screenName}`,
          corroborated: true,
          tense: "current",
          verified_at: new Date().toISOString(),
          recall_work_count: xAdmittedCount,
          recall_exhausted: xEffectiveExhausted,
          recall_failure: xHydrationIncomplete
            ? "hydration_incomplete"
            : xEffectiveExhausted
              ? "none"
              : xIdentity.seedTweetCount === null && xWalk.exhausted
                ? "official_total_unavailable"
                : (xWalk.failure || "transient"),
          recall_official_total: xIdentity.seedTweetCount ?? undefined,
          x_user_id: xIdentity.userId,
        });
      }
    } catch {
      // numeric enumeration failure fails closed — enumeration stays incomplete
    }

    // Discovery completeness is a closure input, not just telemetry: X-source exhaustion
    // proves only the X bibliographic source. When profile/bio discovery failed AND no
    // other positive identity evidence exists, the possibility of an undiscovered personal
    // site/publisher source stays OPEN — the record must not silently complete.
    const discoveryOpen =
      !personalDomain &&
      !xWebsite.websiteUrl &&
      fxUser === null &&
      !ssrIdentityRef?.bioWebsiteUrl;
    if (discoveryOpen) {
      xClosureEdges.push({
        kind: "cross_platform_employer",
        publication: "personal_site_discovery",
        publisher_domain: "x.com",
        claim_text: `https://x.com/${handle}`,
        claim_source: "x_profile_identity_discovery",
        corroboration_url: `https://x.com/${handle}`,
        corroborated: true,
        tense: "current",
        verified_at: new Date().toISOString(),
        recall_work_count: 0,
        recall_exhausted: false,
        recall_failure: "profile_discovery_failed",
      });
    }

    // RSSHub `/twitter/user` is a social timeline (RSSHub classifies it as
    // `ViewType.SocialMedia`). Treat it only as an identity/avatar/bio source and
    // as a candidate list: each candidate must be positively verified through the
    // long-form `tweet.article` object before entering an author's bibliography.
    const unverifiedXCandidates = [...l1X.articles, ...catalogXArticles].filter((a) => {
      const host = normalizeDomain(null, a.url);
      return host ? isXHost(host) : false;
    });
    for (const article of l1X.articles) {
      const host = normalizeDomain(null, article.url);
      if (!host || isXHost(host)) continue;
      const normalizedTargetName = normalizeAuthorKeyName(displayName);
      const exactCoauthor = (article.byline_authors || []).some(
        (byline) => normalizeAuthorKeyName(byline) === normalizedTargetName
      );
      if (
        exactCoauthor ||
        isArticleStrictlyForXAuthor(
          article.url,
          article.title,
          article.author_name || displayName,
          handle,
          displayName,
          personalDomain
        )
      ) {
        appendArticle(article);
      }
    }
    const verifiedTimelineOrCatalogXArticles = await verifyXArticleCandidates(
      unverifiedXCandidates,
      handle
    );
    for (const a of verifiedTimelineOrCatalogXArticles) {
      if (
        isArticleStrictlyForXAuthor(
          a.url,
          a.title,
          displayName,
          handle,
          displayName,
          personalDomain,
          hasVerifiedXArticleEvidence(a)
        )
      ) {
        appendArticle(a);
      }
    }

    for (const a of catalogXArticles) {
      const host = normalizeDomain(null, a.url);
      if (!host || isXHost(host)) continue;
      if (isArticleStrictlyForXAuthor(a.url, a.title, displayName, handle, displayName, personalDomain)) {
        appendArticle(a);
      }
    }
    const seedXArticleUrls = (params.seedArticleUrls || []).filter(
      (url) => String(url || "").trim() && String(url || "").trim() !== String(params.rawArticleUrl || "").trim()
    );
    for (const seededXArticle of await verifySeedXArticleUrls(seedXArticleUrls)) {
      if (
        isArticleStrictlyForXAuthor(
          seededXArticle.url,
          seededXArticle.title,
          displayName,
          handle,
          displayName,
          personalDomain,
          hasVerifiedXArticleEvidence(seededXArticle)
        )
      ) {
        appendArticle(seededXArticle);
      }
    }

    if (
      sourceXArticle &&
      isArticleStrictlyForXAuthor(
        sourceXArticle.url,
        sourceXArticle.title,
        displayName,
        handle,
        displayName,
        personalDomain,
        hasVerifiedXArticleEvidence(sourceXArticle)
      )
    ) {
      appendArticle(sourceXArticle);
    }
  }

  // Cross-platform cold-start evidence can merge a verified Medium/Substack/blog feed
  // into an X-first author. The feed still has to prove exact target authorship itself;
  // the curation link is only recall evidence, never truth. Saved source memory must also
  // be re-harvested on ordinary refreshes: queue jobs intentionally carry only the stable
  // author identity, not a snapshot of every previously verified newsletter feed.
  let rememberedNativeFeedUrls: string[] = [];
  if (env?.CONTENT_BUCKET && (params.existingAuthorId || handle)) {
    const existingXRegistry = await lookupAuthorRegistry(env, {
      authorId: params.existingAuthorId || undefined,
      sameAs: handle ? [`https://x.com/${handle}`] : [],
    });
    rememberedNativeFeedUrls = [
      existingXRegistry.record?.feed_url || "",
      ...(existingXRegistry.record?.source_feeds || []).map((sourceFeed) => sourceFeed.feedUrl || ""),
    ]
      .map((url) => String(url || "").trim())
      .filter((url) => Boolean(url) && !isXTimelineFeedUrl(url));
  }
  const rememberedNativeFeedKeys = new Set(
    rememberedNativeFeedUrls.map((url) => canonicalizeArticleUrlForDedup(url) || url)
  );
  const seedNativeFeedUrls = Array.from(new Set([
    params.seedFeedUrl || "",
    ...(params.seedFeedUrls || []),
    ...rememberedNativeFeedUrls,
  ].map((url) => String(url || "").trim()).filter(Boolean)))
    .filter((url) => {
      const key = canonicalizeArticleUrlForDedup(url) || url;
      // Registry source memory was admitted by an earlier verified pipeline and may be re-harvested.
      // Fresh caller/curation-selected feeds are only recall hints: exact display-name bylines are
      // weak evidence, so they must also be owned by the site/profile linked from the X bio.
      return rememberedNativeFeedKeys.has(key) || seedFeedProvesXOwnership(url, xWebsite);
    })
    .slice(0, 5);
  const seedNativeFeeds = await fetchVerifiedSeedNativeFeeds(seedNativeFeedUrls, displayName, false, feedUrl);
  for (const seedNativeFeed of seedNativeFeeds) {
    const seedChannelMetadataIsAuthor = feedChannelMetadataBelongsToAuthor(seedNativeFeed, displayName);
    if (!feedUrl) feedUrl = seedNativeFeed.feedUrl;
    if (!bio && seedChannelMetadataIsAuthor && seedNativeFeed.bio) bio = seedNativeFeed.bio;
    if (!avatarUrl && seedChannelMetadataIsAuthor && seedNativeFeed.avatarUrl && !isLikelyLogoOrIconImageUrl(seedNativeFeed.avatarUrl, true)) {
      avatarUrl = seedNativeFeed.avatarUrl;
      source = "native_rss_feed";
    }
    fetchedPageUrls.push(seedNativeFeed.feedUrl);
    layer1SourceFeeds = mergeAuthorSourceFeedReferences([
      {
        layer: "native_rss",
        sourceUrl: seedNativeFeed.feedUrl,
        feedUrl: seedNativeFeed.feedUrl,
        rsshubRoute: null,
      },
    ], layer1SourceFeeds);
    for (const a of seedNativeFeed.articles) {
      appendArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, "x.com"),
        source_name: a.source_name || seedNativeFeed.title || displayName,
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        evidence_url: seedNativeFeed.feedUrl,
        evidence_source_url: seedNativeFeed.feedUrl,
      });
    }
  }

  // Layer 1b: Personal site RSS/Atom/JSON Feed + HTML index discovery
  if (personalDomain) {
    const homepagePage = await fetchHomepageWithFallback(personalDomain);
    if (homepagePage) {
      const siteSignals = extractSignalsFromHtml(
        homepagePage.html,
        homepagePage.finalUrl,
        displayName
      );
      const siteOrigin = (() => {
        try {
          return new URL(homepagePage.finalUrl).origin;
        } catch {
          return `https://${personalDomain}`;
        }
      })();
      if (!bio) bio = siteSignals.jsonLdAuthorBio || siteSignals.metaDescription || null;
      if (!avatarUrl) {
        if (siteSignals.jsonLdAuthorImage) {
          avatarUrl = siteSignals.jsonLdAuthorImage;
          source = "json_ld_author_image";
        } else if (siteSignals.relMeGithubUser) {
          avatarUrl = `https://github.com/${siteSignals.relMeGithubUser}.png?size=200`;
          source = "rel_me_github";
        } else if (siteSignals.htmlAvatarImgUrl) {
          avatarUrl = siteSignals.htmlAvatarImgUrl;
          source = "html_avatar_img";
        }
      }
      if (!handle) {
        const siteHandle =
          siteSignals.relMeTwitterHandle ||
          siteSignals.jsonLdTwitterHandle ||
          siteSignals.twitterCreatorHandle ||
          siteSignals.twitterProfileLinkHandle;
        if (siteHandle) {
          handle = siteHandle;
          sameAs.add(`https://x.com/${siteHandle}`);
        }
      }

      const l1Personal = await discoverAuthorViaLayer1(
        {
          domain: personalDomain,
          authorName: displayName,
          isPersonalSite: true,
          homepageUrl: homepagePage.finalUrl,
          homepageHtml: homepagePage.html,
        },
        env
      );
      if (l1Personal.feedUrl) {
        feedUrl = l1Personal.feedUrl;
        fetchedPageUrls.push(l1Personal.feedUrl);
      } else if (siteSignals.feedUrl) {
        feedUrl = siteSignals.feedUrl;
      }
      fetchedPageUrls.push(homepagePage.finalUrl);
      nextArchiveUrls.push(
        ...extractPaginationLinksFromHtml(homepagePage.html, homepagePage.finalUrl, personalDomain)
      );
      if (l1Personal.layer !== "none" && layer1Kind === "none") {
        layer1Kind = l1Personal.layer;
      }
      for (const a of l1Personal.articles) {
        appendArticle({
          title: a.title,
          url: a.url,
          published_at: a.published_at,
          summary: a.summary,
          source_domain: extractArticleOwnDomain(a.url, personalDomain),
          source_name: a.source_name || displayName,
          cover_image_url: a.cover_image_url,
        });
      }

      const htmlIndex = await discoverHtmlIndexArticlesWithPagination(
        siteOrigin,
        homepagePage,
        siteSignals.indexPageUrls,
        personalDomain,
        displayName,
        { isPersonalSite: true, authorName: displayName }
      );
      fetchedPageUrls.push(...htmlIndex.fetchedUrls);
      nextArchiveUrls.push(...htmlIndex.nextArchiveUrls);
      for (const a of htmlIndex.articles) appendArticle(a);
    }
  }

  // Append verified free Apple iTunes podcast episodes BEFORE deciding Layer 2 Firecrawl trigger
  const xPodcastEpisodes = await podcastPromise;
  for (const ep of xPodcastEpisodes) appendArticle(ep);

  // Layer 2: Firecrawl Cloud v2 fallback ONLY when missing avatar OR < 20 textual works (ZERO credits when the textual bibliography already reaches 20)
  let usedFirecrawl = false;
  let deepSearchAttempted = false;
  let deepDiscoveryCompleted = false;
  if (
    shouldTriggerFirecrawlFallback({ avatarUrl, articlesCount: countEditorialBibliographyWorks(articles) }) &&
    isFirecrawlConfigured(env)
  ) {
    const fc = await enrichAuthorViaFirecrawl(
      {
        authorName: displayName,
        domain: personalDomain || "x.com",
        isPersonalSite: Boolean(personalDomain),
        profileUrl: personalDomain ? `https://${personalDomain}/` : handle ? `https://x.com/${handle}` : null,
        handle,
        bio,
        existingAvatarUrl: avatarUrl,
        existingArticlesCount: countEditorialBibliographyWorks(articles),
        fetchedPageUrls,
        existingArticleUrls: articles.map((a) => a.url),
      },
      env
    );
    if (fc.usedFirecrawl) {
      usedFirecrawl = true;
      deepSearchAttempted =
        fc.endpointsUsed.includes("search") && fc.archiveContinuationAttempted === true;
      deepDiscoveryCompleted = didFirecrawlDeepSearchSucceed(fc) && (!handle || xArticleEnumerationComplete);
      fetchedPageUrls.push(...fc.fetchedPageUrls);
      nextArchiveUrls.push(...fc.nextArchiveUrls);
      if (!avatarUrl && fc.avatarUrl) {
        avatarUrl = fc.avatarUrl;
        source = fc.avatarSource ?? "firecrawl_scrape";
      }
      if (!bio && fc.bio) bio = fc.bio;
      if (!feedUrl && fc.feedUrl) feedUrl = fc.feedUrl;
      for (const u of fc.sameAs) sameAs.add(u);
      const firecrawlXCandidates: ResolvedAuthorArticle[] = [];
      for (const a of fc.articles) {
        const host = normalizeDomain(null, a.url);
        const isXCandidate = Boolean(host && isXHost(host));
        if (
          isArticleStrictlyForXAuthor(
            a.url,
            a.title,
            a.author_name,
            handle,
            displayName,
            personalDomain,
            isXCandidate || hasVerifiedXArticleEvidence(a)
          )
        ) {
          if (isXCandidate && !hasVerifiedXArticleEvidence(a)) {
            firecrawlXCandidates.push(a);
          } else {
            appendArticle(a);
          }
        }
      }
      for (const a of await verifyXArticleCandidates(firecrawlXCandidates, handle)) {
        appendArticle(a);
      }
    }
  }

  // Google News can supplement recall, but every candidate still needs deterministic/Jev
  // attribution verification before entering the bibliography.
  if (articles.length === 0 && displayName.split(/\s+/).length >= 2 && isGoogleNewsRecallEnabled(env)) {
    const newsArticles = await fetchGoogleNewsRssArticles(
      displayName,
      null,
      undefined,
      null,
      24,
      env,
      createGoogleNewsDecodeBudget(8)
    );
    const verifiedNews = await verifyGoogleNewsRecallCandidates(env, newsArticles.slice(0, 16), {
      authorName: displayName,
      primaryDomain: personalDomain || "x.com",
      bio,
      knownTitles: articles.slice(0, 5).map((article) => article.title),
    });
    for (const a of verifiedNews.accepted) {
      const host = normalizeDomain(null, a.url);
      if (host && isXHost(host)) {
        if (
          !isArticleStrictlyForXAuthor(
            a.url,
            a.title,
            null,
            handle,
            displayName,
            personalDomain,
            hasVerifiedXArticleEvidence(a)
          )
        ) {
          continue;
        }
      }
      appendArticle(a);
    }
  }

  // Verified unavatar.io/x/<handle> fallback
  if (!avatarUrl && handle) {
    const unavatarX = `https://unavatar.io/x/${encodeURIComponent(handle)}?fallback=false`;
    if (await headCheckImageUrl(unavatarX, EXTERNAL_CHECK_TIMEOUT_MS)) {
      avatarUrl = unavatarX;
      source = "rel_me_x";
    }
  }

  const effectiveDomain = personalDomain || "x.com";
  const enrichmentLayer = determineEnrichmentLayer(
    layer1Kind,
    usedFirecrawl,
    fxUser ? "fxtwitter" : "native_signals"
  );

  return finalizeAndPersistAuthorRecord(
    {
      requestedDomain: "x.com",
      requestedAuthor: cleanedAuthor || displayName,
      requestedHandle: handle,
      domain: effectiveDomain,
      displayName,
      isPersonalSite: true,
      avatarSourceUrl: avatarUrl,
      avatarSource: source,
      avatarLicense: inferDefaultAvatarLicense(source),
      avatarAttribution: null,
      feedUrl,
      profileUrl: handle ? `https://x.com/${handle}` : null,
      rsshubRoute,
      sourceFeeds: mergeAuthorSourceFeedReferences(
        handle && articles.some((article) => article.content_kind === "x_article")
          ? [{ layer: "native_rss", sourceUrl: `https://x.com/${handle}`, feedUrl: null, rsshubRoute: null }]
          : [],
        layer1SourceFeeds
      ),
      bio,
      sameAs: Array.from(sameAs).slice(0, 15),
      articles,
      fetchedPageUrls,
      nextArchiveUrls,
      deepDiscoveryCompleted,
      deepDiscoveryAttempted: deepSearchAttempted,
      xArticleEnumerationComplete: handle ? xArticleEnumerationComplete : undefined,
      crossPlatformEvidence: xClosureEdges as never,
      discoveryTelemetry: {
        personal_site_discovery: personalDomain
          ? { outcome: "discovered", domain: personalDomain }
          : xWebsite.websiteUrl
            ? { outcome: "bio_link_present_unresolved", url: xWebsite.websiteUrl }
            : fxUser === null
              ? { outcome: "profile_fetch_failed" }
              : { outcome: "no_bio_link" },
        firecrawl_deep_discovery: deepDiscoveryCompleted ? "completed" : deepSearchAttempted ? "attempted_incomplete" : "not_attempted",
        x_uid_resolution: xUidResolutionOutcome,
      },
      enrichmentLayer,
      enrichmentStatus: determineEnrichmentStatus(avatarUrl, countEditorialBibliographyWorks(articles), false, nextArchiveUrls.length > 0),
      identityConflict: false,
      existingAuthorId: params.existingAuthorId,
      consumedLedgerTokens: params.consumedLedgerTokens,
      directArticleUrl: params.rawArticleUrl,
      persistToRegistry: true,
    },
    env,
    ctx,
    requestUrl
  );
}

async function isWikidataIdentityTrustedForAuthor(
  identity: WikidataAuthorIdentity | null,
  input: {
    authorName: string;
    domain: string;
    existingSameAs?: string[];
  },
  env?: AuthorRegistryEnv
): Promise<boolean> {
  if (!identity || identity.ambiguous) return false;
  const inputHost = normalizeRegistryDomain(input.domain);
  if (
    inputHost &&
    (identity.notableWorkWebsites || []).some((url) => normalizeRegistryDomain(url) === inputHost)
  ) {
    // Wikidata's work→author edge plus the work's official site is structured bibliographic
    // evidence, not a guessed personal-homepage/P856 self-loop. It is strong enough to trust
    // the already name-compatible identity for cross-platform source recall.
    return true;
  }
  const independentSameAs = (input.existingSameAs || []).filter((url) => {
    try {
      const host = new URL(url).hostname.toLowerCase().replace(/^www\./, "");
      return host !== "wikidata.org" && !host.endsWith(".wikipedia.org");
    } catch {
      return false;
    }
  });
  const disambiguation = await disambiguateAuthorIdentityWithJev(
    {
      displayName: input.authorName,
      domain: input.domain,
      bio: null,
      sameAs: independentSameAs,
      sampleTitles: [],
    },
    {
      displayName: identity.label,
      domain: "wikidata.org",
      bio: identity.description,
      sameAs: identity.sameAs,
      sampleTitles: [],
    },
    env
  );
  return disambiguation.decision === "same_person";
}


function extractAuthorMigrationUrlsFromHtml(html: string, baseUrl: string, currentDomain: string): string[] {
  const { document } = parseHTML(html);
  const currentHost = normalizeRegistryDomain(currentDomain);
  const urls: string[] = [];
  const seenHosts = new Set<string>();
  const anchors = Array.from(document.querySelectorAll("a")).slice(0, 500);
  for (const anchor of anchors) {
    // Some real legacy blogs use uppercase HREF; linkedom preserves attribute case there.
    const href = anchor.getAttribute("href") || anchor.getAttribute("HREF");
    const resolved = resolveAbsoluteHttpUrl(href, baseUrl);
    if (!resolved) continue;
    let host = "";
    try {
      host = normalizeRegistryDomain(new URL(resolved).hostname);
    } catch {
      continue;
    }
    if (!host || host === currentHost || seenHosts.has(host)) continue;
    const context = `${anchor.textContent || ""} ${anchor.parentElement?.textContent || ""}`
      .replace(/\s+/g, " ")
      .slice(0, 500);
    // Migration/moved-site language written on the author's own controlled page is strong
    // source-recall evidence, but the target still must independently verify the same writer
    // through an exact author feed before it becomes identity/source memory.
    if (!/\b(?:my\s+)?new\s+(?:blog|site|newsletter|home)\b|\b(?:moved|moving)\s+(?:to|over\s+to)\b|\bnow\s+writing\s+at\b/i.test(context)) {
      continue;
    }
    seenHosts.add(host);
    urls.push(resolved);
    if (urls.length >= 3) break;
  }
  return urls;
}

async function discoverVerifiedAuthorMigrationFeeds(
  homepagePage: { html: string; finalUrl: string } | null,
  domain: string,
  authorName: string
): Promise<Array<{ sourceUrl: string; feed: ParsedFeedDocument }>> {
  if (!homepagePage) return [];
  const migrationUrls = extractAuthorMigrationUrlsFromHtml(homepagePage.html, homepagePage.finalUrl, domain);
  const verified: Array<{ sourceUrl: string; feed: ParsedFeedDocument }> = [];
  for (const migrationUrl of migrationUrls.slice(0, 2)) {
    const migrationPage = await fetchHtmlWithTimeout(migrationUrl, FAST_PROFILE_PROBE_TIMEOUT_MS);
    const feedCandidates: string[] = [];
    if (migrationPage) {
      feedCandidates.push(...discoverAlternateFeedUrlsFromHtml(migrationPage.html, migrationPage.finalUrl));
    }
    try {
      const origin = new URL(migrationPage?.finalUrl || migrationUrl).origin;
      feedCandidates.push(`${origin}/feed`, `${origin}/feed.xml`, `${origin}/rss.xml`, `${origin}/atom.xml`);
    } catch {
      continue;
    }
    for (const feedCandidate of Array.from(new Set(feedCandidates)).slice(0, 6)) {
      const parsed = await fetchVerifiedSeedNativeFeed(feedCandidate, authorName, true);
      if (parsed) {
        verified.push({ sourceUrl: migrationUrl, feed: parsed });
        break;
      }
    }
  }
  return verified;
}

export async function harvestVerifiedNotableWorkSite(
  input: {
    authorName: string;
    siteUrl: string;
    currentDomain: string;
  },
  env?: AuthorResolveEnv
): Promise<{
  sourceUrl: string;
  feedUrl: string;
  articles: ResolvedAuthorArticle[];
  sourceFeeds: AuthorSourceFeedReference[];
  fetchedUrls: string[];
  nextArchiveUrls: string[];
} | null> {
  const currentHost = normalizeRegistryDomain(input.currentDomain);
  let siteHost = "";
  try {
    siteHost = normalizeRegistryDomain(new URL(input.siteUrl).hostname);
  } catch {
    return null;
  }
  if (!siteHost || siteHost === currentHost) return null;

  const homepagePage = await fetchHtmlWithTimeout(input.siteUrl, FAST_PROFILE_PROBE_TIMEOUT_MS);
  if (!homepagePage?.html) return null;
  const layer1 = await discoverAuthorViaLayer1(
    {
      domain: siteHost,
      authorName: input.authorName,
      isPersonalSite: true,
      homepageUrl: homepagePage.finalUrl,
      homepageHtml: homepagePage.html,
    },
    env
  );
  if (!layer1.feedUrl) return null;

  const targetName = normalizedExactPersonName(input.authorName);
  const articleHasExplicitTargetByline = (article: { byline_authors?: string[] | null }) =>
    (article.byline_authors || []).some((byline) => normalizedExactPersonName(byline) === targetName);
  const articleHasExactTargetEvidence = (article: { author_name?: string | null; byline_authors?: string[] | null }) =>
    normalizedExactPersonName(article.author_name || "") === targetName || articleHasExplicitTargetByline(article);
  const hasExactTargetEvidence = layer1.articles.some(articleHasExactTargetEvidence);
  // Shallow-feed false-negative guard: the latest-N feed surfacing coauthors/guest rows
  // (Matt Stoller vs Lee Hepner) must NEVER abort the whole source — exact-author
  // filtering still gates row ADMISSION, but machine-readable archive probing (WP/Ghost/
  // substack/html pagination) proceeds regardless, since archive evidence itself carries
  // exact first-party bylines. Without this, prolific archive authors zero out whenever a
  // coauthor currently dominates the shallow feed window.
  const feedProvesTargetPresence = hasExactTargetEvidence;
  // Historical archive pages on a personal/periodical site often omit repeated bylines because
  // the whole publication is single-author. Only use owner-style extraction when the feed evidence
  // shows no conflicting author; otherwise every card must carry exact author evidence through the
  // normal non-personal extraction path.
  const hasConflictingFeedAuthor = layer1.distinctAuthors.some(
    (name) => normalizedExactPersonName(name) && normalizedExactPersonName(name) !== targetName
  );

  let canonicalOrigin = `https://${siteHost}`;
  try {
    canonicalOrigin = new URL(homepagePage.finalUrl).origin;
  } catch {
    // Keep the host-derived origin fallback.
  }

  const articles: ResolvedAuthorArticle[] = [];
  const seen = new Set<string>();
  const appendUnique = (article: ResolvedAuthorArticle) => {
    const key = canonicalizeArticleUrlForDedup(article.url) || article.url;
    if (!key || seen.has(key)) return;
    seen.add(key);
    articles.push(article);
  };
  for (const article of layer1.articles) {
    if (hasConflictingFeedAuthor && !articleHasExplicitTargetByline(article)) continue;
    appendUnique(normalizeRegistryArticle({
      title: article.title,
      url: article.url,
      published_at: article.published_at,
      summary: article.summary,
      source_domain: extractArticleOwnDomain(article.url, siteHost),
      source_name: article.source_name || siteHost,
      cover_image_url: article.cover_image_url,
      content_kind: article.content_kind,
      audio_url: article.audio_url ?? null,
      evidence_url: article.evidence_url ?? layer1.feedUrl,
      evidence_source_url: article.evidence_source_url ?? layer1.feedUrl,
    }));
  }

  const fetchedUrls = [homepagePage.finalUrl, layer1.feedUrl];
  const nextArchiveUrls: string[] = [];
  const homepageSignals = extractSignalsFromHtml(homepagePage.html, homepagePage.finalUrl, input.authorName);
  const htmlIndex = await discoverHtmlIndexArticlesWithPagination(
    canonicalOrigin,
    homepagePage,
    homepageSignals.indexPageUrls,
    siteHost,
    input.authorName,
    { isPersonalSite: !hasConflictingFeedAuthor && feedProvesTargetPresence, authorName: input.authorName }
  );
  fetchedUrls.push(...htmlIndex.fetchedUrls);
  // Mixed-author archive pages cannot be replayed later with owner-style personal-site
  // extraction. Keep their already exact-attributed first-page works, but do not queue
  // unattributed continuation pages as if the whole archive belonged to the target author.
  if (!hasConflictingFeedAuthor && feedProvesTargetPresence) nextArchiveUrls.push(...htmlIndex.nextArchiveUrls);
  for (const article of htmlIndex.articles) {
    if ((hasConflictingFeedAuthor || !feedProvesTargetPresence) && !articleHasExactTargetEvidence(article)) continue;
    appendUnique(normalizeRegistryArticle(article));
  }

  const sourceFeeds = layer1.sourceFeeds && layer1.sourceFeeds.length > 0
    ? layer1.sourceFeeds.map((sourceFeed) => ({
        layer: sourceFeed.layer,
        sourceUrl: sourceFeed.sourceUrl,
        feedUrl: sourceFeed.feedUrl,
        rsshubRoute: sourceFeed.rsshubRoute,
        rsshubRouteSourceUrl: sourceFeed.rsshubRouteSourceUrl || null,
      }))
    : [{
        layer: "native_rss" as const,
        sourceUrl: homepagePage.finalUrl,
        feedUrl: layer1.feedUrl,
        rsshubRoute: layer1.rsshubRoute,
      }];
  return {
    sourceUrl: homepagePage.finalUrl,
    feedUrl: layer1.feedUrl,
    articles,
    sourceFeeds,
    fetchedUrls: Array.from(new Set(fetchedUrls)),
    nextArchiveUrls,
  };
}

async function fetchVerifiedSeedNativeFeed(
  seedFeedUrl: string | null | undefined,
  authorName: string,
  isPersonalSite: boolean,
  alreadyDiscoveredFeedUrl?: string | null
): Promise<ParsedFeedDocument | null> {
  const clean = (seedFeedUrl || "").trim();
  if (!clean) return null;
  if (
    alreadyDiscoveredFeedUrl &&
    canonicalizeArticleUrlForDedup(alreadyDiscoveredFeedUrl) === canonicalizeArticleUrlForDedup(clean)
  ) {
    return null;
  }
  const parsed = await fetchAndParseFeed(clean, {
    timeoutMs: EXTERNAL_CHECK_TIMEOUT_MS,
    maxArticles: 30,
    authorName,
    isPersonalSite,
  });
  if (!parsed || !isFeedAuthoredByTarget(parsed, authorName)) return null;
  return parsed;
}

async function fetchVerifiedSeedNativeFeeds(
  seedFeedUrls: ReadonlyArray<string> | null | undefined,
  authorName: string,
  isPersonalSite: boolean,
  alreadyDiscoveredFeedUrl?: string | null
): Promise<ParsedFeedDocument[]> {
  const uniqueUrls = Array.from(new Set((seedFeedUrls || []).map((url) => String(url || "").trim()).filter(Boolean))).slice(0, 5);
  const feeds: ParsedFeedDocument[] = [];
  for (const url of uniqueUrls) {
    const parsed = await fetchVerifiedSeedNativeFeed(url, authorName, isPersonalSite, alreadyDiscoveredFeedUrl);
    if (parsed && !feeds.some((feed) => canonicalizeArticleUrlForDedup(feed.feedUrl) === canonicalizeArticleUrlForDedup(parsed.feedUrl))) {
      feeds.push(parsed);
    }
  }
  return feeds;
}

/**
 * Non-bibliographic commerce/publisher-product surfaces: book-product catalog pages,
 * publisher title pages, storefronts, event/profile utilities. These are NEVER works in an
 * author bibliography regardless of how they were discovered — the author wrote the book,
 * but the publisher's product page is not a bibliographic work row (no authored text at URL).
 * Category-level structural rule, not a per-author hardcode.
 */
function isCommerceOrProductSurface(url: string): boolean {
  // Signal-driven structural classification — zero host rules. Publisher-catalog and
  // book-retailer product pages share a generic URL grammar across vendors:
  //   1. an ISBN-13 (978/979-prefixed 13-digit) as any path segment or terminal suffix;
  //   2. explicit commerce verbs/nouns in path segments (/isbn, /product, /shop, /store, /buy, /cart);
  //   3. catalog grammar: /books or /titles segment combined with a numeric product id segment.
  // Bibliographic essays/reviews never carry these shapes; when in doubt the classifier
  // fails open (row survives) and exact-byline/adapter evidence decides instead.
  try {
    const u = new URL(url);
    const path = u.pathname.toLowerCase();
    const segments = path.split("/").filter(Boolean);
    if (segments.some((seg) => /^97[89]\d{10}$/.test(seg) || /^97[89]-?\d{9,10}-?\d?$/.test(seg.replace(/-/g, "")))) return true;
    if (/(?:^|\/)isbn[\/=]/i.test(path)) return true;
    if (segments.some((seg) => seg === "product" || seg === "products" || seg === "shop" || seg === "store" || seg === "buy" || seg === "cart" || seg === "checkout")) return true;
    const catalogIdx = segments.findIndex((seg) => seg === "books" || seg === "titles");
    if (catalogIdx !== -1 && segments.slice(catalogIdx + 1).some((seg) => /^\d{4,}$/.test(seg))) return true;
    // ISBN embedded in a terminal slug (publisher catalogs append it to the title slug).
    const terminal = segments[segments.length - 1] || "";
    if (/97[89]\d{10}/.test(terminal.replace(/-/g, ""))) return true;
    return false;
  } catch {
    return false;
  }
}

export const __test_isCommerceOrProductSurface = isCommerceOrProductSurface;

/**
 * Adapter-authoritative enforcement: when a publisher capability adapter produced
 * structured author-exact rows for a domain (kind_authoritative), that adapter's result is
 * the authoritative authored set for the domain. Same-domain rows arriving through generic
 * paths (SSR profile surfaces, feed cards, same-as discovery) that are neither authoritative
 * nor exact-byline-verified are edited-surface/other-author pollution — Aeon profiles mix
 * authored essays with articles the author merely EDITED, and only the GraphQL authoredArticles
 * chain separates them. Exact byline rows survive independently of adapter membership because
 * they carry their own authorship evidence.
 */
function enforceAdapterAuthoritativeDomains(
  articles: RegistryAuthorArticle[],
  authorName: string
): { kept: RegistryAuthorArticle[]; droppedEditedSurface: number; droppedCommerce: number } {
  const authoritativeDomains = new Set<string>();
  for (const article of articles) {
    if (article.kind_authoritative === true) {
      const dom = (article.source_domain || normalizeRegistryDomain(article.url) || "").toLowerCase();
      if (dom) authoritativeDomains.add(dom);
    }
  }
  const normalizedTarget = normalizeAuthorKeyName(authorName);
  const kept: RegistryAuthorArticle[] = [];
  let droppedEditedSurface = 0;
  let droppedCommerce = 0;
  for (const article of articles) {
    if (isCommerceOrProductSurface(article.url)) {
      droppedCommerce += 1;
      continue;
    }
    const dom = (article.source_domain || normalizeRegistryDomain(article.url) || "").toLowerCase();
    if (dom && authoritativeDomains.has(dom) && article.kind_authoritative !== true) {
      const bylines = Array.isArray(article.byline_authors) ? article.byline_authors : [];
      const exactByline = bylines.some((byline) => normalizeAuthorKeyName(String(byline || "")) === normalizedTarget && normalizedTarget.length > 0);
      if (!exactByline) {
        droppedEditedSurface += 1;
        continue;
      }
    }
    kept.push(article);
  }
  return { kept, droppedEditedSurface, droppedCommerce };
}

async function enrichMultiAuthorWriter(
  params: {
    domain: string;
    deadlineMs?: number | null;
    rawAuthor: string;
    rawHandle?: string | null;
    rawArticleUrl: string | null;
    preFetchedArticlePage?: { html: string; finalUrl: string } | null;
    existingAuthorId?: string | null;
    existingProfileUrl?: string | null;
    existingSameAs?: ReadonlyArray<string> | null;
    existingSourceFeeds?: ReadonlyArray<AuthorSourceFeedReference> | null;
    substackResumeCursor?: string | null;
    deepwalkResumeCursor?: string | null;
    xResumeCursors?: ReadonlyMap<string, string>;
    deepwalkResumeCursors?: ReadonlyMap<string, string>;
    xPriorCountedIds?: ReadonlySet<string>;
    xTokenByUid?: ReadonlyMap<string, string>;
    deepwalkTokenByDomain?: ReadonlyMap<string, string>;
    consumedLedgerTokens?: Set<string>;
    adapterLedgerUrls?: ReadonlyArray<string>;
    seedProfileUrl?: string | null;
    seedHomepageUrl?: string | null;
    seedFeedUrl?: string | null;
    seedFeedUrls?: ReadonlyArray<string> | null;
    seedArticleUrls?: ReadonlyArray<string> | null;
  },
  env?: AuthorResolveEnv,
  ctx?: ExecutionContext,
  requestUrl?: string | null
): Promise<AuthorResolvePayload> {
  const { domain, rawAuthor, rawArticleUrl } = params;

  if (!rawAuthor || shouldRejectPublicationAuthorName(rawAuthor, domain)) {
    capturePostHogEvent(
      env,
      "publisher_logo_missing",
      { domain, is_multi_author: true, author_hint: rawAuthor || null },
      ctx
    );
    return finalizeAndPersistAuthorRecord(
      {
        requestedDomain: domain,
        requestedAuthor: rawAuthor,
        domain,
        displayName: rawAuthor || domain,
        isPersonalSite: false,
        avatarSourceUrl: null,
        avatarSource: "multi_author_publication",
        avatarLicense: null,
        avatarAttribution: null,
        feedUrl: null,
        profileUrl: null,
        rsshubRoute: null,
        bio: null,
        sameAs: [],
        articles: [],
        enrichmentLayer: "none",
        enrichmentStatus: "partial",
        identityConflict: false,
        persistToRegistry: false,
      },
      env,
      ctx,
      requestUrl
    );
  }

  const safeArticleUrl = normalizeSafeArticleUrl(rawArticleUrl, domain);
  // Article input is still meaningful even when the publisher blocks the direct HTML fetch
  // (for example DataDome returns no article page): the original URL may itself be an author
  // archive/profile candidate for RSSHub Radar. Do not let a null prefetched page erase it.
  const hasArticleInput = Boolean(safeArticleUrl);

  let earlyProfilePagePromise: Promise<{ html: string; finalUrl: string } | null> | null = null;
  let earlyProfileTargetUrl: string | null = null;
  const triggerEarlyProfileFetch = (discoveredUrl: string) => {
    if (!earlyProfilePagePromise && discoveredUrl) {
      earlyProfileTargetUrl = discoveredUrl;
      earlyProfilePagePromise = fetchHtmlWithTimeout(discoveredUrl, 3_000, MAX_AUTHOR_ARCHIVE_HTML_CHARS);
    }
  };

  const wikidataIdentityPromise = lookupWikidataAuthorIdentity(rawAuthor, { domain });
  const existingIdentitySameAs = (params.existingSameAs || []).filter(
    (url): url is string => typeof url === "string" && Boolean(url.trim())
  );
  const articlePagePromise = params.preFetchedArticlePage !== undefined
    ? Promise.resolve(params.preFetchedArticlePage)
    : safeArticleUrl
      ? fetchHtmlWithTimeout(safeArticleUrl)
      : Promise.resolve(null);
  const wikidataIdentityTrustedPromise = Promise.all([wikidataIdentityPromise, articlePagePromise]).then(([identity, articleEvidencePage]) => {
    const evidenceSameAs = [...existingIdentitySameAs];
    if (articleEvidencePage) {
      const targetIdentity = extractTargetPersonIdentityLinksFromHtml(
        articleEvidencePage.html,
        articleEvidencePage.finalUrl,
        rawAuthor
      );
      if (targetIdentity.authorUrl) evidenceSameAs.push(targetIdentity.authorUrl);
      evidenceSameAs.push(...targetIdentity.sameAs);
    }
    return isWikidataIdentityTrustedForAuthor(
      identity,
      { authorName: rawAuthor, domain, existingSameAs: evidenceSameAs },
      env
    );
  });
  // Wikidata P856 is only a hypothesis for publisher writers. Probe it in parallel for
  // latency, but do not use the resulting homepage as identity evidence unless independent
  // publisher evidence later trusts that Wikidata identity.
  const personalSitePromise = wikidataIdentityPromise.then((identity) =>
    discoverPersonalWebsiteForWriter(rawAuthor, env, params.seedHomepageUrl || identity?.officialWebsites?.[0] || null, params.substackResumeCursor ?? null)
  );
  const preProbedLayer1Promise = !hasArticleInput
    ? Promise.all([wikidataIdentityPromise, wikidataIdentityTrustedPromise]).then(([identity, identityTrusted]) =>
        discoverAuthorViaLayer1(
          {
            domain,
            authorName: rawAuthor,
            isPersonalSite: false,
            sameAs: [
              ...existingIdentitySameAs,
              ...(identityTrusted && identity ? identity.sameAs : []),
            ],
            onProfileUrlDiscovered: triggerEarlyProfileFetch,
          },
          env
        )
      )
    : Promise.resolve(null);

  const [articlePage, wikiLookup, personalSite, catalogArticles, podcastEpisodes, preProbedLayer1, wikidataIdentity, initialWikidataIdentityTrusted] =
    await Promise.all([
      articlePagePromise,
      resolveWikipediaPortrait([rawAuthor]),
      personalSitePromise,
      fetchR2CatalogArticlesForAuthor(env, { authorName: rawAuthor, domain }),
      fetchFreePodcastEpisodesForAuthor(rawAuthor),
      preProbedLayer1Promise,
      wikidataIdentityPromise,
      wikidataIdentityTrustedPromise,
    ]);

  let avatarUrl: string | null = null;
  let source: AuthorAvatarSource = "none";
  let avatarLicense: AvatarLicense | null = null;
  let avatarAttribution: string | null = null;
  let bio: string | null = null;
  let feedUrl: string | null = null;
  let rsshubRoute: string | null = null;
  let rsshubRouteSourceUrl: string | null = null;
  let publisherAuthorProfileUrl: string | null = null;
  const knownPublisherLogos = new Set<string>();
  const sameAs = new Set<string>();
  const observedSameAs = new Set<string>();
  const addSameAsIdentity = (url: string | null | undefined, observed = true) => {
    const clean = (url || "").trim();
    if (!clean) return;
    sameAs.add(clean);
    if (observed) observedSameAs.add(clean);
  };
  for (const existingSameAsUrl of params.existingSameAs || []) {
    if (typeof existingSameAsUrl === "string" && existingSameAsUrl.trim()) {
      sameAs.add(existingSameAsUrl.trim());
    }
  }
  addSameAsIdentity(params.seedProfileUrl);
  addSameAsIdentity(params.seedHomepageUrl);
  let wikidataIdentityTrusted = initialWikidataIdentityTrusted;
  const addTrustedWikidataIdentities = () => {
    if (!wikidataIdentity || !wikidataIdentityTrusted) return;
    for (const identityUrl of wikidataIdentity.sameAs) addSameAsIdentity(identityUrl);
  };
  addTrustedWikidataIdentities();
  if (
    params.existingProfileUrl &&
    normalizeRegistryDomain(params.existingProfileUrl) === domain &&
    isAuthorScopedFeedUrl(params.existingProfileUrl, rawAuthor)
  ) {
    publisherAuthorProfileUrl = params.existingProfileUrl;
    sameAs.add(params.existingProfileUrl); // cached identity seed only; not fresh evidence
  }
  if (
    !publisherAuthorProfileUrl &&
    params.seedProfileUrl &&
    normalizeRegistryDomain(params.seedProfileUrl) === domain &&
    isAuthorScopedFeedUrl(params.seedProfileUrl, rawAuthor)
  ) {
    // A cold-start or direct-input author archive URL (contributor sitemap, curated directory,
    // editorial pack evidence) is the strongest recall entrance a traditional-media writer has.
    // It must be harvested like an article-discovered profile, not merely recorded as identity.
    publisherAuthorProfileUrl = params.seedProfileUrl;
  }
  const independentIdentityEvidence = new Set<string>(existingIdentitySameAs);
  if (personalSite && params.seedHomepageUrl) {
    for (const url of personalSite.sameAs) independentIdentityEvidence.add(url);
    if (wikidataIdentity && !wikidataIdentityTrusted) {
      const wasTrusted = wikidataIdentityTrusted;
      wikidataIdentityTrusted = await isWikidataIdentityTrustedForAuthor(
        wikidataIdentity,
        {
          authorName: rawAuthor,
          domain,
          existingSameAs: Array.from(independentIdentityEvidence),
        },
        env
      );
      if (!wasTrusted && wikidataIdentityTrusted) addTrustedWikidataIdentities();
    }
  }
  const { articles, append: appendArticle } = createArticleAppender(MAX_RESOLVED_ARTICLES, {
    authorName: rawAuthor,
    isPersonalSite: false,
  });  const fetchedPageUrls: string[] = [];
  const nextArchiveUrls: string[] = [];
// Transactional adapter-ledger consumption (multi-author owner): same single-owner /
  // domain-keyed / state-replacement contract as the personal path. Runs before the
  // discovery pipeline so drained continuation state shapes this run's ledger exactly.
  if (Array.isArray(params.adapterLedgerUrls) && params.adapterLedgerUrls.length > 0) {
    const consumptionDeadlineMs = typeof params.deadlineMs === "number" ? params.deadlineMs : null;
    for (const token of params.adapterLedgerUrls.slice(0, 8)) {
      if (consumptionDeadlineMs !== null && Date.now() >= consumptionDeadlineMs) break;
      let tokenHost = domain;
      try {
        tokenHost = normalizeRegistryDomain(new URL(token).hostname) || domain;
      } catch {
        // malformed tokens fall back to the primary domain context
      }
      try {
        const consumed = await fetchIncrementalArchivePage(token, {
          authorId: params.existingAuthorId || "",
          authorName: rawAuthor,
          domain: tokenHost,
          isPersonalSite: false,
          ...(consumptionDeadlineMs !== null ? { deadlineMs: consumptionDeadlineMs } : {}),
        }, env);
        if (!consumed) continue;
        const outcome = classifyAdapterTokenConsumption(consumed);
        if (outcome === "keep") continue;
        if (outcome === "consume_terminal") {
          params.consumedLedgerTokens?.add(token);
          continue;
        }
        for (const row of consumed.articles || []) {
          appendArticle(row as ResolvedAuthorArticle);
        }
        const rawNext = Array.isArray(consumed.discoveredNextUrls) ? consumed.discoveredNextUrls : [];
        // No-forward-progress preservation: identical re-ledgered token means transient
        // failure at the resume cursor — the original must survive byte-identically.
        if (rawNext.includes(token)) {
          continue;
        }
        const replacements = rawNext.filter((u) => u && u !== token);
        params.consumedLedgerTokens?.add(token);
        for (const replacement of replacements) {
          if (!nextArchiveUrls.includes(replacement)) nextArchiveUrls.push(replacement);
        }
        if (Array.isArray(consumed.articles) && consumed.articles.length > 0) fetchedPageUrls.push(token);
      } catch {
        // consumption failure keeps the token — fail closed, no evidence invented
      }
    }
  }
  const archiveSourceFeeds: AuthorSourceFeedReference[] = [];
  let googleNewsCandidates: ResolvedAuthorArticle[] = [];

  const normalizeComparableUrl = (u?: string | null): string =>
    (u || "").trim().toLowerCase().replace(/\/+$/, "");

  const isBlockedAuthorAvatar = (candidate: string): boolean => {
    const lower = candidate.trim().toLowerCase();
    if (!lower) return true;
    if (knownPublisherLogos.has(lower)) return true;
    return isLikelyLogoOrIconImageUrl(candidate, true);
  };

  const applyProfilePageSignals = (
    page: { html: string; finalUrl: string },
    allowUpgradeWeakAvatar = false
  ): ExtractedPageSignals => {
    const profSignals = extractSignalsFromHtml(page.html, page.finalUrl, rawAuthor);
    if (profSignals.jsonLdPublisherLogo) {
      knownPublisherLogos.add(profSignals.jsonLdPublisherLogo.toLowerCase());
    }
    if (profSignals.appleTouchIconUrl) {
      knownPublisherLogos.add(profSignals.appleTouchIconUrl.toLowerCase());
    }

    const canSetAvatar = !avatarUrl || allowUpgradeWeakAvatar;
    if (
      canSetAvatar &&
      profSignals.jsonLdAuthorImage &&
      !isBlockedAuthorAvatar(profSignals.jsonLdAuthorImage) &&
      (!profSignals.jsonLdAuthorName || !namesConflict(rawAuthor, profSignals.jsonLdAuthorName))
    ) {
      avatarUrl = profSignals.jsonLdAuthorImage;
      source = "json_ld_author_image";
    } else if (
      canSetAvatar &&
      profSignals.htmlAvatarImgUrl &&
      !isBlockedAuthorAvatar(profSignals.htmlAvatarImgUrl)
    ) {
      avatarUrl = profSignals.htmlAvatarImgUrl;
      source = "html_avatar_img";
    }

    if (!bio) {
      const jsonLdBio =
        profSignals.jsonLdAuthorBio &&
        (!profSignals.jsonLdAuthorName || !namesConflict(rawAuthor, profSignals.jsonLdAuthorName))
          ? profSignals.jsonLdAuthorBio
          : null;
      const nonBoilerplateMeta =
        profSignals.metaDescription &&
        !isBoilerplateAuthorMetaDescription(profSignals.metaDescription, rawAuthor)
          ? profSignals.metaDescription
          : null;
      bio =
        jsonLdBio ||
        nonBoilerplateMeta ||
        extractProfileBioFromHtml(page.html, rawAuthor) ||
        profSignals.metaDescription ||
        null;
    }

    if (
      !feedUrl &&
      profSignals.feedUrl &&
      (isAuthorScopedFeedUrl(profSignals.feedUrl, rawAuthor) ||
        feedUrlMatchesProfilePrefix(profSignals.feedUrl, page.finalUrl))
    ) {
      feedUrl = profSignals.feedUrl;
    }
    for (const u of profSignals.jsonLdSameAs) addSameAsIdentity(u);
    for (const u of profSignals.relMeUrls) addSameAsIdentity(u);
    return profSignals;
  };

  // 1. Article page JSON-LD Person signals (strictly excluding publication logos)
  if (articlePage) {
    const artSignals = extractSignalsFromHtml(articlePage.html, articlePage.finalUrl, rawAuthor);
    if (artSignals.jsonLdPublisherLogo) {
      knownPublisherLogos.add(artSignals.jsonLdPublisherLogo.toLowerCase());
    }
    if (artSignals.appleTouchIconUrl) {
      knownPublisherLogos.add(artSignals.appleTouchIconUrl.toLowerCase());
    }
    if (
      artSignals.jsonLdAuthorImage &&
      !isBlockedAuthorAvatar(artSignals.jsonLdAuthorImage) &&
      (!artSignals.jsonLdAuthorName || !namesConflict(rawAuthor, artSignals.jsonLdAuthorName))
    ) {
      avatarUrl = artSignals.jsonLdAuthorImage;
      source = "json_ld_author_image";
    }
    if (
      artSignals.jsonLdAuthorBio &&
      (!artSignals.jsonLdAuthorName || !namesConflict(rawAuthor, artSignals.jsonLdAuthorName))
    ) {
      bio = artSignals.jsonLdAuthorBio;
    }

    const exactStructuredAuthor =
      structuredAuthorNameForTarget(artSignals.jsonLdAuthorNames, rawAuthor) ||
      structuredPersonNameForTarget(artSignals.metaAuthorName, rawAuthor);
    if (exactStructuredAuthor && safeArticleUrl) {
      const directTitle = extractArticleTitleFromHtmlDocument(articlePage.html);
      if (directTitle) {
        appendArticle({
          title: directTitle,
          url: articlePage.finalUrl || safeArticleUrl,
          published_at: null,
          summary: artSignals.metaDescription,
          source_domain: extractArticleOwnDomain(articlePage.finalUrl || safeArticleUrl, domain),
          source_name: artSignals.ogSiteName || domain,
          cover_image_url: artSignals.ogImageUrl,
          content_kind: "article",
          author_name: exactStructuredAuthor,
          evidence_url: articlePage.finalUrl || safeArticleUrl,
          evidence_source_url: safeArticleUrl,
          author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
        });
      }
    }

    const targetIdentity = extractTargetPersonIdentityLinksFromHtml(
      articlePage.html,
      articlePage.finalUrl,
      rawAuthor
    );
    if (targetIdentity.authorUrl) {
      addSameAsIdentity(targetIdentity.authorUrl);
      independentIdentityEvidence.add(targetIdentity.authorUrl);
      if (isAuthorScopedFeedUrl(targetIdentity.authorUrl, rawAuthor)) {
        publisherAuthorProfileUrl = targetIdentity.authorUrl;
      }
    }
    for (const u of targetIdentity.sameAs) {
      addSameAsIdentity(u);
      independentIdentityEvidence.add(u);
    }
  }

  // 2. Layer 1 Discovery + Publisher Author Profile HTML Extraction (parallel where possible)
  let profilePage: { html: string; finalUrl: string } | null = null;
  let fetchedProfileUrl: string | null = null;
  let layer1: Layer1AuthorDiscoveryResult;

  if (preProbedLayer1) {
    layer1 = preProbedLayer1;
    if (publisherAuthorProfileUrl) {
      profilePage =
        earlyProfilePagePromise &&
        normalizeComparableUrl(earlyProfileTargetUrl) === normalizeComparableUrl(publisherAuthorProfileUrl)
          ? await earlyProfilePagePromise
          : await fetchHtmlWithTimeout(publisherAuthorProfileUrl, 3_000, MAX_AUTHOR_ARCHIVE_HTML_CHARS);
      fetchedProfileUrl = profilePage?.finalUrl || publisherAuthorProfileUrl;
      if (profilePage) {
        fetchedPageUrls.push(publisherAuthorProfileUrl, profilePage.finalUrl);
        nextArchiveUrls.push(
          ...extractPaginationLinksFromHtml(profilePage.html, profilePage.finalUrl, domain)
        );
        applyProfilePageSignals(profilePage);
      }
    }
  } else if (publisherAuthorProfileUrl) {
    const [fetchedPage, initialLayer1] = await Promise.all([
      fetchHtmlWithTimeout(publisherAuthorProfileUrl, 3_000, MAX_AUTHOR_ARCHIVE_HTML_CHARS),
      discoverAuthorViaLayer1(
        {
          domain,
          authorName: rawAuthor,
          isPersonalSite: false,
          articleUrl: articlePage?.finalUrl || safeArticleUrl,
          articleHtml: articlePage?.html || null,
          profileUrl: publisherAuthorProfileUrl,
          sameAs: Array.from(sameAs),
        },
        env
      ),
    ]);
    profilePage = fetchedPage;
    fetchedProfileUrl = fetchedPage?.finalUrl || publisherAuthorProfileUrl;
    if (profilePage) {
      fetchedPageUrls.push(publisherAuthorProfileUrl, profilePage.finalUrl);
      nextArchiveUrls.push(
        ...extractPaginationLinksFromHtml(profilePage.html, profilePage.finalUrl, domain)
      );
      applyProfilePageSignals(profilePage);
    }
    layer1 = initialLayer1;
  } else {
    layer1 = await discoverAuthorViaLayer1(
      {
        domain,
        authorName: rawAuthor,
        isPersonalSite: false,
        articleUrl: articlePage?.finalUrl || safeArticleUrl,
        articleHtml: articlePage?.html || null,
        sameAs: Array.from(sameAs),
      },
      env
    );
  }

  // 2b. If Layer 1 discovered a profileUrl (e.g., parent of `/authors/<slug>/feed/`),
  //     immediately use the in-flight or freshly fetched profile HTML for real portrait + bio
  //     BEFORE falling back to feed channel icons!
  if (layer1.profileUrl) {
    if (!publisherAuthorProfileUrl) {
      publisherAuthorProfileUrl = layer1.profileUrl;
    }
    addSameAsIdentity(layer1.profileUrl);
    if (
      !profilePage &&
      normalizeComparableUrl(fetchedProfileUrl) !== normalizeComparableUrl(layer1.profileUrl)
    ) {
      profilePage =
        earlyProfilePagePromise &&
        normalizeComparableUrl(earlyProfileTargetUrl) === normalizeComparableUrl(layer1.profileUrl)
          ? await earlyProfilePagePromise
          : await fetchHtmlWithTimeout(layer1.profileUrl, 3_000, MAX_AUTHOR_ARCHIVE_HTML_CHARS);
      fetchedProfileUrl = profilePage?.finalUrl || layer1.profileUrl;
      if (profilePage) {
        fetchedPageUrls.push(layer1.profileUrl, profilePage.finalUrl);
        nextArchiveUrls.push(
          ...extractPaginationLinksFromHtml(profilePage.html, profilePage.finalUrl, domain)
        );
        applyProfilePageSignals(profilePage);
      }
    }
  }

  // Complete native discovery once author-profile HTML is available. The first Layer 1 probe
  // intentionally runs before that HTML arrives; RSSHub/social success must not hide a
  // publisher-declared custom <link rel="alternate"> author feed.
  if (profilePage && layer1.layer !== "native_rss") {
    const fromProfileHtml = await discoverAuthorViaLayer1(
      {
        domain,
        authorName: rawAuthor,
        isPersonalSite: false,
        profileUrl: profilePage.finalUrl,
        profileHtml: profilePage.html,
        sameAs: Array.from(sameAs),
        skipRssHub: true,
      },
      env
    );
    if (fromProfileHtml.layer === "native_rss") {
      layer1 =
        layer1.layer === "none"
          ? fromProfileHtml
          : mergeLayer1AuthorDiscoveryResults(fromProfileHtml, layer1);
    }
  }

  // 2c. If neither Layer 1 RSS nor article HTML found a profile page yet, probe standard CMS
  //     author HTML profile pages (`/authors/<slug>/`, `/author/<slug>/`) with bounded 2.5s timeout
  //     BEFORE falling through to slow paid Firecrawl!
  if (!profilePage && !publisherAuthorProfileUrl) {
    const probedProfile = await probeStandardCmsAuthorProfilePage(
      domain,
      rawAuthor,
      FAST_PROFILE_PROBE_TIMEOUT_MS
    );
    if (probedProfile) {
      profilePage = probedProfile;
      publisherAuthorProfileUrl = probedProfile.finalUrl;
      fetchedProfileUrl = probedProfile.finalUrl;
      addSameAsIdentity(probedProfile.finalUrl);
      fetchedPageUrls.push(probedProfile.finalUrl);
      nextArchiveUrls.push(
        ...extractPaginationLinksFromHtml(probedProfile.html, probedProfile.finalUrl, domain)
      );
      applyProfilePageSignals(probedProfile);

      const fromProbedProfile = await discoverAuthorViaLayer1(
        {
          domain,
          authorName: rawAuthor,
          isPersonalSite: false,
          profileUrl: probedProfile.finalUrl,
          profileHtml: probedProfile.html,
          sameAs: Array.from(sameAs),
        },
        env
      );
      if (fromProbedProfile.layer !== "none") {
        layer1 =
          layer1.layer === "none"
            ? fromProbedProfile
            : mergeLayer1AuthorDiscoveryResults(fromProbedProfile, layer1);
      }
    }
  }


  let effectiveLayer1Kind: "rsshub" | "native_rss" | "none" = layer1.layer;
  let googleNewsAttributionIncomplete = false;

  // Google News is a free recall-candidate layer, not an acceptance decision. Exact
  // author-name items can reveal publisher author archives that ordinary CMS probes miss;
  // those archives then enter the normal Layer 1/archive verification pipeline.
  if (rawAuthor.split(/\s+/).length >= 2 && isGoogleNewsRecallEnabled(env)) {
    const googleDecodeBudget = createGoogleNewsDecodeBudget();
    const targetedGoogleResult = await fetchGoogleNewsRssArticlesDetailed(
      rawAuthor,
      domain,
      undefined,
      null,
      24,
      env,
      googleDecodeBudget
    );
    const targetedGoogleCandidates = targetedGoogleResult.articles;
    const broadGoogleResult = domain
      ? await fetchGoogleNewsRssArticlesDetailed(rawAuthor, null, (title) => {
          const sourceStripped = title.replace(/\s+-\s+[^-]+$/, "").trim();
          return normalizedExactPersonName(sourceStripped) === normalizedExactPersonName(rawAuthor);
        }, null, 32, env, googleDecodeBudget)
      : { articles: [], incomplete: false };
    const broadGoogleCandidates = broadGoogleResult.articles;
    if (targetedGoogleResult.incomplete || broadGoogleResult.incomplete) googleNewsAttributionIncomplete = true;
    const exactArchiveTitle = (title: string) => {
      const sourceStripped = title.replace(/\s+-\s+[^-]+$/, "").trim();
      return normalizedExactPersonName(sourceStripped) === normalizedExactPersonName(rawAuthor);
    };
    const broadDomainCounts = new Map<string, number>();
    for (const candidate of broadGoogleCandidates) {
      const host = normalizeRegistryDomain(candidate.evidence_source_url || "") || normalizeRegistryDomain(candidate.source_domain || "");
      if (!host || host === domain || host === "news.google.com") continue;
      broadDomainCounts.set(host, (broadDomainCounts.get(host) || 0) + 1);
    }
    const expansionDomains = Array.from(broadDomainCounts.entries())
      .sort((a, b) => b[1] - a[1])
      .slice(0, 6)
      .map(([host]) => host);
    const expandedGoogleResults = await Promise.all(
      expansionDomains.map((host) =>
        fetchGoogleNewsRssArticlesDetailed(rawAuthor, host, exactArchiveTitle, null, 16, env, googleDecodeBudget).catch(() => ({
          articles: [],
          incomplete: true,
        }))
      )
    );
    const expandedGoogleCandidates = expandedGoogleResults.flatMap((result) => result.articles);
    const articlesFacetGoogleResult = await fetchGoogleNewsRssArticlesDetailed(
      rawAuthor,
      null,
      undefined,
      "articles",
      24,
      env,
      googleDecodeBudget
    ).catch(() => ({ articles: [], incomplete: true }));
    const articlesFacetGoogleCandidates = articlesFacetGoogleResult.articles;
    if (
      expandedGoogleResults.some((result) => result.incomplete) ||
      articlesFacetGoogleResult.incomplete
    ) {
      googleNewsAttributionIncomplete = true;
    }
    googleNewsCandidates = Array.from(
      new Map(
        [...targetedGoogleCandidates, ...broadGoogleCandidates, ...expandedGoogleCandidates, ...articlesFacetGoogleCandidates].map((candidate) => [
          canonicalArticleMatchKey(candidate.url) || canonicalArticleMatchKey(candidate.evidence_url || candidate.url),
          candidate,
        ] as const)
      ).values()
    );
    if (
      googleNewsCandidates.some(
        (candidate) =>
          candidate.google_news_decode_failed === true &&
          candidate.google_news_decode_reason !== "google_news_decode_not_requested"
      )
    ) {
      googleNewsAttributionIncomplete = true;
    }
    const discoveredArchiveUrls = new Set<string>();
    for (const candidate of googleNewsCandidates) {
      if (!isExactGoogleNewsAuthorArchiveCandidate(candidate.title, candidate.url, rawAuthor)) continue;
      // A cached archive that Google surfaces again is still a fresh observation. Marking it
      // observed is what allows weak cached identities to survive authoritative supersede;
      // archives absent from the new evidence round remain eligible for cleanup.
      addSameAsIdentity(candidate.url);
      discoveredArchiveUrls.add(candidate.url);
      if (normalizeRegistryDomain(candidate.url) === domain && !publisherAuthorProfileUrl) {
        publisherAuthorProfileUrl = candidate.url;
      }
    }

    if (discoveredArchiveUrls.size > 0) {
      const fromGoogleNewsIdentities = await discoverAuthorViaLayer1(
        {
          domain,
          authorName: rawAuthor,
          isPersonalSite: false,
          articleUrl: articlePage?.finalUrl || safeArticleUrl,
          articleHtml: articlePage?.html || null,
          profileUrl: profilePage?.finalUrl || publisherAuthorProfileUrl || null,
          profileHtml: profilePage?.html || null,
          sameAs: Array.from(sameAs),
        },
        env
      );
      if (fromGoogleNewsIdentities.layer !== "none") {
        layer1 =
          layer1.layer === "none"
            ? fromGoogleNewsIdentities
            : mergeLayer1AuthorDiscoveryResults(fromGoogleNewsIdentities, layer1);
      }
    }

    // Direct article candidates remain recall candidates until deterministic evidence or Jev
    // verifies authorship. Model/API failure is incomplete, never proof of non-authorship.
    const exactArchiveGoogleCandidates = googleNewsCandidates.filter((candidate) =>
      isExactGoogleNewsAuthorArchiveCandidate(candidate.title, candidate.url, rawAuthor)
    );
    if (exactArchiveGoogleCandidates.length > 0) {
      await markGoogleNewsCandidateVerificationOutcome(
        rawAuthor,
        exactArchiveGoogleCandidates,
        { accepted: [], unevaluated: [] },
        env
      );
    }
    const directVerificationCandidates = googleNewsCandidates
      .filter((candidate) =>
        !isGoogleNewsArticleUrl(candidate.url) &&
        !isExactGoogleNewsAuthorArchiveCandidate(candidate.title, candidate.url, rawAuthor)
      )
      .slice(0, 16);
    const googleVerification = await verifyGoogleNewsRecallCandidates(env, directVerificationCandidates, {
      authorName: rawAuthor,
      primaryDomain: domain,
      bio,
      knownTitles: articles.slice(0, 5).map((article) => article.title),
    });
    await markGoogleNewsCandidateVerificationOutcome(rawAuthor, directVerificationCandidates, googleVerification, env);
    if (googleVerification.incomplete) googleNewsAttributionIncomplete = true;
    for (const accepted of googleVerification.accepted) appendArticle(accepted);
  }

  // Independently discovered author archives must be harvested even when neither Firecrawl
  // nor RSSHub is available. The archive adapter first tries author-scoped feeds/RSSHub and
  // then falls back to exact per-card author evidence in the archive HTML itself.
  const rememberedArchiveUrls = (params.existingSourceFeeds || [])
    .flatMap((sourceFeed) => [sourceFeed.sourceUrl, sourceFeed.rsshubRouteSourceUrl])
    .filter((url): url is string => typeof url === "string" && Boolean(url.trim()));
  const independentArchiveUrls = Array.from(new Set([...Array.from(sameAs), ...rememberedArchiveUrls])).filter((identityUrl) =>
    isHighPrecisionEditorialArchiveUrl(identityUrl, rawAuthor)
  );
  if (independentArchiveUrls.length > 0) {
    const independentArchiveFeeds = await discoverOfficialArchiveFeedArticles(
      {
        authorName: rawAuthor,
        archiveUrls: independentArchiveUrls,
        maxArchives: 6,
        maxArticlesPerArchive: MAX_PERSISTED_AUTHOR_ARTICLES,
      },
      env
    );
    for (const archiveFeedUrl of independentArchiveFeeds.feedUrls) {
      fetchedPageUrls.push(archiveFeedUrl);
      if (!feedUrl) feedUrl = archiveFeedUrl;
    }
    if (!rsshubRoute && independentArchiveFeeds.rsshubRoutes.length > 0) {
      rsshubRoute = independentArchiveFeeds.rsshubRoutes[0];
    }
    if (effectiveLayer1Kind === "none" && independentArchiveFeeds.layers.length > 0) {
      effectiveLayer1Kind = independentArchiveFeeds.layers[0];
    }
    archiveSourceFeeds.push(...independentArchiveFeeds.sourceFeeds);
    nextArchiveUrls.push(...independentArchiveFeeds.nextArchiveUrls.filter((url) => !nextArchiveUrls.includes(url)));
    for (const a of independentArchiveFeeds.articles) {
      appendArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, domain),
        source_name: a.source_name || extractArticleOwnDomain(a.url, domain),
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        author_name: a.author_name ?? null,
        evidence_url: a.evidence_url ?? null,
        evidence_source_url: a.evidence_source_url ?? null,
        author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      });
    }
  }

  // A user-supplied direct article remains a high-value candidate, not automatic truth. If
  // Google News surfaces the same URL it is already included in directVerificationCandidates
  // above; only the shared deterministic/Jev verification result may admit it. Exact Google
  // recall alone must not override conflicting metadata or bypass Jev for ambiguous items.
  if (!wikidataIdentityTrusted && profilePage && wikidataIdentity) {
    const publisherTargetIdentity = extractTargetPersonIdentityLinksFromHtml(
      profilePage.html,
      profilePage.finalUrl,
      rawAuthor
    );
    if (publisherTargetIdentity.authorUrl) independentIdentityEvidence.add(publisherTargetIdentity.authorUrl);
    for (const url of publisherTargetIdentity.sameAs) independentIdentityEvidence.add(url);
    wikidataIdentityTrusted = await isWikidataIdentityTrustedForAuthor(
      wikidataIdentity,
      {
        authorName: rawAuthor,
        domain,
        existingSameAs: Array.from(independentIdentityEvidence),
      },
      env
    );
    if (wikidataIdentityTrusted) {
      for (const identityUrl of wikidataIdentity.sameAs) addSameAsIdentity(identityUrl);
      const fromTrustedIdentities = await discoverAuthorViaLayer1(
        {
          domain,
          authorName: rawAuthor,
          isPersonalSite: false,
          articleUrl: articlePage?.finalUrl || safeArticleUrl,
          articleHtml: articlePage?.html || null,
          profileUrl: profilePage.finalUrl,
          profileHtml: profilePage.html,
          sameAs: Array.from(sameAs),
        },
        env
      );
      if (fromTrustedIdentities.layer !== "none") {
        layer1 =
          layer1.layer === "none"
            ? fromTrustedIdentities
            : mergeLayer1AuthorDiscoveryResults(fromTrustedIdentities, layer1);
      }
    }
  }

  // Trusted X identity doubles as a free cross-platform recall channel. The timeline itself
  // is never a subscription feed or a work; only external links whose publisher pages carry
  // exact structured authorship evidence are admitted.
  const identityXHandle = Array.from(sameAs)
    .map((identityUrl) => extractXHandleFromAnyUrl(identityUrl))
    .find((handle): handle is string => Boolean(handle));
  if (identityXHandle) {
    const xExternalLinkCandidates = await fetchPublicXExternalLinkCandidates(identityXHandle, 4, 12);
    await Promise.all(
      xExternalLinkCandidates.map(async (candidate) => {
        const verified = await fetchExactStructuredAuthorArticle(candidate.url, rawAuthor, domain, candidate.provenanceUrl);
        if (verified) appendArticle(verified);
      })
    );
  }

  if (layer1.rsshubRoute) {
    rsshubRoute = layer1.rsshubRoute;
    rsshubRouteSourceUrl = layer1DiscoveryRecoveredWorks(layer1) ? layer1.rsshubRouteSourceUrl || null : null;
  }
  if (
    layer1.feedUrl &&
    (layer1.layer === "rsshub" ||
      isAuthorScopedFeedUrl(layer1.feedUrl, rawAuthor) ||
      (publisherAuthorProfileUrl ? feedUrlMatchesProfilePrefix(layer1.feedUrl, publisherAuthorProfileUrl) : false))
  ) {
    feedUrl = layer1.feedUrl;
    fetchedPageUrls.push(layer1.feedUrl);
  }
  if (
    !avatarUrl &&
    layer1.avatarUrl &&
    !isBlockedAuthorAvatar(layer1.avatarUrl) &&
    (layer1.layer === "rsshub" || isAuthorScopedFeedUrl(layer1.feedUrl || "", rawAuthor))
  ) {
    avatarUrl = layer1.avatarUrl;
    source = layer1.layer === "rsshub" ? "rsshub_feed" : "native_rss_feed";
  }
  for (const a of layer1.articles) {
    appendArticle({
      title: a.title,
      url: a.url,
      published_at: a.published_at,
      summary: a.summary,
      source_domain: extractArticleOwnDomain(a.url, domain),
      source_name: a.source_name || domain,
      cover_image_url: a.cover_image_url,
      content_kind: a.content_kind,
      audio_url: a.audio_url ?? null,
    });
  }

  const seedNativeFeedUrls = Array.from(new Set([
    params.seedFeedUrl || "",
    ...(params.seedFeedUrls || []),
  ].map((url) => String(url || "").trim()).filter(Boolean))).slice(0, 5);
  const seedNativeFeeds = await fetchVerifiedSeedNativeFeeds(
    seedNativeFeedUrls,
    rawAuthor,
    false,
    layer1.feedUrl
  );
  for (const seedNativeFeed of seedNativeFeeds) {
    const seedChannelMetadataIsAuthor = feedChannelMetadataBelongsToAuthor(seedNativeFeed, rawAuthor);
    if (!feedUrl) feedUrl = seedNativeFeed.feedUrl;
    if (!bio && seedChannelMetadataIsAuthor && seedNativeFeed.bio) bio = seedNativeFeed.bio;
    if (!avatarUrl && seedChannelMetadataIsAuthor && seedNativeFeed.avatarUrl && !isBlockedAuthorAvatar(seedNativeFeed.avatarUrl)) {
      avatarUrl = seedNativeFeed.avatarUrl;
      source = "native_rss_feed";
    }
    fetchedPageUrls.push(seedNativeFeed.feedUrl);
    archiveSourceFeeds.push({
      layer: "native_rss",
      sourceUrl: seedNativeFeed.feedUrl,
      feedUrl: seedNativeFeed.feedUrl,
      rsshubRoute: null,
    });
    for (const a of seedNativeFeed.articles) {
      appendArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, domain),
        source_name: a.source_name || domain,
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        evidence_url: seedNativeFeed.feedUrl,
        evidence_source_url: seedNativeFeed.feedUrl,
      });
    }
  }

  let nativeProfileAttributionIncomplete = false;
  // 4. Articles from profile page HTML (if Layer 1 didn't already populate a full first page)
  if (profilePage && countEditorialBibliographyWorks(articles) < MIN_SUFFICIENT_ARTICLES) {
    const profileArticles = extractArticlesFromHtml(
      profilePage.html,
      profilePage.finalUrl,
      domain,
      domain,
      { isPersonalSite: false, authorName: rawAuthor }
    );
    // Native profile pages can mix author cards with site-wide recommendation/news modules.
    // Apply the same per-item attribution verification as Firecrawl profile candidates before
    // any link is allowed into the canonical bibliography.
    const verifiedProfileArticles = await verifyCrossWebCandidatesWithJev(
      env,
      profileArticles.map((article) => ({
        title: article.title,
        url: article.url,
        published_at: article.published_at ?? null,
        summary: article.summary ?? null,
        source_name: article.source_name ?? null,
        source_domain: article.source_domain ?? null,
        cover_image_url: article.cover_image_url ?? null,
        content_kind: article.content_kind,
        audio_url: article.audio_url ?? null,
        author_name: article.author_name ?? null,
        byline_authors: article.byline_authors || [],
      })),
      {
        authorName: rawAuthor,
        primaryDomain: domain,
        bio,
        knownTitles: articles.slice(0, 5).map((article) => article.title),
      },
      { unattributedFallback: "reject", fetchPageEvidence: true }
    );
    if (verifiedProfileArticles.incomplete) nativeProfileAttributionIncomplete = true;
    for (const a of verifiedProfileArticles.accepted) {
      appendArticle({
        ...a,
        evidence_url: profilePage.finalUrl,
        evidence_source_url: profilePage.finalUrl,
        author_attribution_precision_version: AUTHOR_BIBLIOGRAPHY_PRECISION_VERSION,
      });
    }
  }

  // 4b. High-value cross-platform seed articles carried by merged cold-start identities.
  // X long-form candidates still require the canonical FxTwitter article object and exact
  // handle match; a curation/ranking link is never bibliographic truth by itself.
  for (const verifiedSeedArticle of await verifySeedXArticleUrls(params.seedArticleUrls)) {
    appendArticle(verifiedSeedArticle);
  }

  // 5. Verified R2 Discover Catalog articles written by this exact author
  for (const a of catalogArticles) appendArticle(a);

  // 6. Verified personal website portrait, bio, feed & essays. A Wikidata P856 homepage
  // remains only a hypothesis until independent publisher evidence trusts that identity.
  const canUseProbedPersonalSite = Boolean(params.seedHomepageUrl) || !wikidataIdentity?.officialWebsites?.[0] || wikidataIdentityTrusted;
  // First-party feed authorship outranks a probed homepage's ownership claim: a misconfigured
  // or poisoned site schema (for example a Ghost default author naming the site developer) can
  // make a publication look like the writer's personal site, but the publication's own feed
  // bylines are independent evidence. When they consistently name exactly one other writer,
  // the site is not the target author's personal site and owner attribution must never apply.
  let personalSiteFeedConflicts = false;
  let personalSiteFeedUnverifiable = false;
  if (personalSite?.feedUrl) {
    const personalSiteFeedProbe = await probeRssFeedAuthorCardinality(
      personalSite.feedUrl,
      normalizeRegistryDomain(personalSite.feedUrl) || domain
    );
    personalSiteFeedConflicts =
      personalSiteFeedProbe.authors.length === 1 && namesConflict(rawAuthor, personalSiteFeedProbe.authors[0]);
    // Fail closed: when the only first-party evidence that could disprove a poisoned
    // ownership claim cannot be fetched, owner attribution is unproven and must not apply.
    personalSiteFeedUnverifiable = !personalSiteFeedProbe.probeOk;
  }
  if (personalSite && canUseProbedPersonalSite && !personalSiteFeedConflicts && !personalSiteFeedUnverifiable) {
    if (!avatarUrl && personalSite.avatarUrl) {
      avatarUrl = personalSite.avatarUrl;
      source = personalSite.avatarSource;
    }
    if (!bio && personalSite.bio) bio = personalSite.bio;
    if (!feedUrl && personalSite.feedUrl) feedUrl = personalSite.feedUrl;
    for (const u of personalSite.sameAs) addSameAsIdentity(u);
    for (const a of personalSite.articles) appendArticle(a);
    fetchedPageUrls.push(...personalSite.fetchedPageUrls);
    nextArchiveUrls.push(...personalSite.nextArchiveUrls);
  }

  // 6b. Verified free Apple iTunes podcast episodes featuring/hosted by this author
  for (const ep of podcastEpisodes) appendArticle(ep);

  // 7. Wikipedia portrait & bio fallback
  if (wikiLookup.result) {
    if (!avatarUrl) {
      avatarUrl = wikiLookup.result.avatarUrl;
      source = "wikipedia_portrait";
      avatarLicense = wikiLookup.result.license;
      avatarAttribution = wikiLookup.result.attribution;
    }
    if (!bio && wikiLookup.result.bio) bio = wikiLookup.result.bio;
    if (wikiLookup.result.pageUrl) addSameAsIdentity(wikiLookup.result.pageUrl);
  }

  // 7b. Feed channel description as bio fallback only if profile/personal/Wikipedia had no bio
  if (!bio && layer1.bio && !isBoilerplateAuthorMetaDescription(layer1.bio, rawAuthor)) {
    bio = layer1.bio;
  }

  // 8. Layer 2: Firecrawl Cloud v2 fallback ONLY when missing avatar OR < 20 textual works
  //    (Skipped completely at $0 cost when Layer 1 + profile HTML already succeeded.)
  let usedFirecrawl = false;
  let deepSearchAttempted = false;
  let deepDiscoveryCompleted = false;
  const layer1ResolvedProfileKeys = new Set<string>();
  if (layer1.profileUrl && layer1RecoveredWorksForProfile(layer1, [layer1.profileUrl])) {
    const resolvedProfileKey = canonicalizeArticleUrlForDedup(layer1.profileUrl);
    if (resolvedProfileKey) layer1ResolvedProfileKeys.add(resolvedProfileKey);
  }
  if (
    shouldTriggerFirecrawlFallback({ avatarUrl, articlesCount: countEditorialBibliographyWorks(articles) }) &&
    isFirecrawlConfigured(env)
  ) {
    const fc = await enrichAuthorViaFirecrawl(
      {
        authorName: rawAuthor,
        domain,
        isPersonalSite: false,
        articleUrl: safeArticleUrl,
        profileUrl: publisherAuthorProfileUrl,
        bio,
        existingAvatarUrl: avatarUrl,
        existingArticlesCount: countEditorialBibliographyWorks(articles),
        fetchedPageUrls,
        existingArticleUrls: articles.map((a) => a.url),
      },
      env
    );
    if (fc.usedFirecrawl) {
      usedFirecrawl = true;
      deepSearchAttempted =
        fc.endpointsUsed.includes("search") && fc.archiveContinuationAttempted === true;
      deepDiscoveryCompleted = didFirecrawlDeepSearchSucceed(fc);
      fetchedPageUrls.push(...fc.fetchedPageUrls);
      nextArchiveUrls.push(...fc.nextArchiveUrls);
      if (!publisherAuthorProfileUrl && fc.profileUrl) {
        publisherAuthorProfileUrl = fc.profileUrl;
      }
      if (fc.profileUrl) addSameAsIdentity(fc.profileUrl);
      for (const u of fc.sameAs) addSameAsIdentity(u);

      // 8b. Post-Firecrawl Feedback Loop:
      //     When Firecrawl discovers a profileUrl (e.g. non-standard `/contributors/...` or `/staff/...`),
      //     immediately feed it back into bounded Layer 1 native RSS probing (`<profileUrl>/feed/` + pagination)
      //     AND profile HTML portrait extraction so bare search snippets are upgraded to full dated,
      //     cover-illustrated articles + real first-party portrait!
      if (fc.profileUrl) {
        const shouldFetchPostProfile =
          normalizeComparableUrl(fetchedProfileUrl) !== normalizeComparableUrl(fc.profileUrl);
        const shouldProbePostFeed = !feedUrl || effectiveLayer1Kind === "none";

        const [postProfilePage, initialPostLayer1] = await Promise.all([
          shouldFetchPostProfile
            ? fetchHtmlWithTimeout(fc.profileUrl, 3_000, MAX_AUTHOR_ARCHIVE_HTML_CHARS)
            : Promise.resolve(null),
          shouldProbePostFeed
            ? discoverAuthorViaLayer1(
                {
                  domain,
                  authorName: rawAuthor,
                  isPersonalSite: false,
                  profileUrl: fc.profileUrl,
                  sameAs: Array.from(sameAs),
                },
                env
              )
            : Promise.resolve(null),
        ]);

        let postLayer1 = initialPostLayer1;
        if (postProfilePage) {
          profilePage = postProfilePage;
          fetchedProfileUrl = postProfilePage.finalUrl;
          fetchedPageUrls.push(fc.profileUrl, postProfilePage.finalUrl);
          nextArchiveUrls.push(
            ...extractPaginationLinksFromHtml(postProfilePage.html, postProfilePage.finalUrl, domain)
          );
          applyProfilePageSignals(postProfilePage, !avatarUrl || source === "firecrawl_search");

          if ((!postLayer1 || postLayer1.layer === "none") && shouldProbePostFeed) {
            const altPostLayer1 = await discoverAuthorViaLayer1(
              {
                domain,
                authorName: rawAuthor,
                isPersonalSite: false,
                profileUrl: postProfilePage.finalUrl,
                profileHtml: postProfilePage.html,
                sameAs: Array.from(sameAs),
              },
              env
            );
            if (altPostLayer1.layer !== "none") {
              postLayer1 = altPostLayer1;
            }
          }
        }

        if (postLayer1 && postLayer1.layer !== "none") {
          const resolvedProfileUrls = [fc.profileUrl, postProfilePage?.finalUrl];
          if (layer1RecoveredWorksForProfile(postLayer1, resolvedProfileUrls)) {
            for (const resolvedProfileUrl of resolvedProfileUrls) {
              const resolvedProfileKey = resolvedProfileUrl ? canonicalizeArticleUrlForDedup(resolvedProfileUrl) : null;
              if (resolvedProfileKey) layer1ResolvedProfileKeys.add(resolvedProfileKey);
            }
          }
          effectiveLayer1Kind = postLayer1.layer;
          if (postLayer1.rsshubRoute && !rsshubRoute) {
            rsshubRoute = postLayer1.rsshubRoute;
            rsshubRouteSourceUrl = layer1DiscoveryRecoveredWorks(postLayer1)
              ? postLayer1.rsshubRouteSourceUrl || null
              : null;
          }
          if (
            postLayer1.feedUrl &&
            (postLayer1.layer === "rsshub" ||
              isAuthorScopedFeedUrl(postLayer1.feedUrl, rawAuthor) ||
              (fc.profileUrl ? feedUrlMatchesProfilePrefix(postLayer1.feedUrl, fc.profileUrl) : false))
          ) {
            feedUrl = postLayer1.feedUrl;
            fetchedPageUrls.push(postLayer1.feedUrl);
          }
          if (
            !avatarUrl &&
            postLayer1.avatarUrl &&
            !isBlockedAuthorAvatar(postLayer1.avatarUrl) &&
            (postLayer1.layer === "rsshub" || isAuthorScopedFeedUrl(postLayer1.feedUrl || "", rawAuthor))
          ) {
            avatarUrl = postLayer1.avatarUrl;
            source = postLayer1.layer === "rsshub" ? "rsshub_feed" : "native_rss_feed";
          }
          if (!bio && postLayer1.bio && !isBoilerplateAuthorMetaDescription(postLayer1.bio, rawAuthor)) {
            bio = postLayer1.bio;
          }
          // Append native RSS articles FIRST so dated, cover-illustrated entries take top priority
          for (const a of postLayer1.articles) {
            appendArticle({
              title: a.title,
              url: a.url,
              published_at: a.published_at,
              summary: a.summary,
              source_domain: extractArticleOwnDomain(a.url, domain),
              source_name: a.source_name || domain,
              cover_image_url: a.cover_image_url,
            });
          }
        }
      }

      if (!avatarUrl && fc.avatarUrl && !isBlockedAuthorAvatar(fc.avatarUrl)) {
        avatarUrl = fc.avatarUrl;
        source = fc.avatarSource ?? "firecrawl_scrape";
      }
      if (!bio && fc.bio) bio = fc.bio;
      if (!feedUrl && fc.feedUrl && isAuthorScopedFeedUrl(fc.feedUrl, rawAuthor)) {
        feedUrl = fc.feedUrl;
      }
      for (const a of fc.articles) appendArticle(a);

      // Firecrawl discovers cross-publication author archives, but Layer 1 initially only knows
      // the original publisher domain. Feed high-precision archive URLs back into RSSHub Radar /
      // native author-feed discovery so official adapters such as author-byline routes can recall
      // many dated works even when the archive HTML itself is bot-blocked.
      if (countEditorialBibliographyWorks(articles) < MIN_SUFFICIENT_ARTICLES) {
        const officialArchiveFeeds = await discoverOfficialArchiveFeedArticles(
          {
            authorName: rawAuthor,
            archiveUrls: fc.sameAs.filter((archiveUrl) => extractArticleOwnDomain(archiveUrl, domain) !== domain),
            archiveHtmlByUrl: fc.archiveHtmlByUrl,
            maxArchives: 4,
            maxArticlesPerArchive: MAX_PERSISTED_AUTHOR_ARTICLES,
          },
          env
        );
        for (const archiveFeedUrl of officialArchiveFeeds.feedUrls) {
          fetchedPageUrls.push(archiveFeedUrl);
          if (!feedUrl) feedUrl = archiveFeedUrl;
        }
        if (!rsshubRoute && officialArchiveFeeds.rsshubRoutes.length > 0) {
          rsshubRoute = officialArchiveFeeds.rsshubRoutes[0];
        }
        if (effectiveLayer1Kind === "none" && officialArchiveFeeds.layers.length > 0) {
          effectiveLayer1Kind = officialArchiveFeeds.layers[0];
        }
        archiveSourceFeeds.push(...officialArchiveFeeds.sourceFeeds);
        nextArchiveUrls.push(...officialArchiveFeeds.nextArchiveUrls.filter((url) => !nextArchiveUrls.includes(url)));
        for (const a of officialArchiveFeeds.articles) {
          appendArticle({
            title: a.title,
            url: a.url,
            published_at: a.published_at,
            summary: a.summary,
            source_domain: extractArticleOwnDomain(a.url, domain),
            source_name: a.source_name || extractArticleOwnDomain(a.url, domain),
            cover_image_url: a.cover_image_url,
            content_kind: a.content_kind,
            audio_url: a.audio_url ?? null,
          });
        }

        const officialArchiveSuccessKeys = new Set(
          officialArchiveFeeds.archiveUrls
            .map((archiveUrl) => canonicalizeArticleUrlForDedup(archiveUrl))
            .filter((key): key is string => Boolean(key))
        );
        const unresolvedArchiveFailure = (fc.targetedEditorialArchiveFailures || []).some((archiveUrl) => {
          const key = canonicalizeArticleUrlForDedup(archiveUrl);
          return !key || (!officialArchiveSuccessKeys.has(key) && !layer1ResolvedProfileKeys.has(key));
        });
        if (unresolvedArchiveFailure) {
          // A bot-blocked/unsupported high-precision archive whose official feed also could not be
          // validated is missing recall evidence, never proof that the bibliography is exhausted.
          deepDiscoveryCompleted = false;
        } else if (
          fc.targetedBibliographySearchCompleted === false &&
          fc.targetedBibliographyQueriesCompleted !== false
        ) {
          // A bot-blocked archive page is not incomplete recall when an official author feed for
          // that same archive succeeded. Recompute completion while preserving attribution and
          // targeted-search transport failure as fail-closed signals.
          deepDiscoveryCompleted = didFirecrawlDeepSearchSucceed({
            ...fc,
            targetedBibliographySearchCompleted: undefined,
          });
        }
      }
    }
  }

  // 10. Bounded, fail-safe `<head>` `og:image` / `twitter:image` cover thumbnail backfill
  //     for any articles that STILL have `cover_image_url === null`
  const finalArticles = await backfillMissingArticleCovers(articles, {
    maxProbes: COVER_BACKFILL_MAX_PROBES,
    timeoutMs: COVER_BACKFILL_TIMEOUT_MS,
  });

  if (!avatarLicense) {
    avatarLicense = inferDefaultAvatarLicense(source);
  }

  if (
    profilePage &&
    finalArticles.some((article) => {
      const evidenceKey = normalizeComparableUrl(article.evidence_source_url || article.evidence_url || null);
      return evidenceKey && evidenceKey === normalizeComparableUrl(profilePage.finalUrl);
    })
  ) {
    // A probed publisher archive is verified source memory only after at least one exact
    // attributed work survives final bibliography filtering. Card extraction alone is recall.
    const profileArchiveKey = canonicalizeArticleUrlForDedup(profilePage.finalUrl) || profilePage.finalUrl;
    const hasVerifiedTransportForArchive = [...archiveSourceFeeds, ...(layer1.sourceFeeds || [])].some((sourceFeed) => {
      if (!sourceFeed.feedUrl && !sourceFeed.rsshubRoute) return false;
      const sourceKey = canonicalizeArticleUrlForDedup(sourceFeed.sourceUrl || "") || sourceFeed.sourceUrl || "";
      const routeSourceKey = canonicalizeArticleUrlForDedup(sourceFeed.rsshubRouteSourceUrl || "") || sourceFeed.rsshubRouteSourceUrl || "";
      return sourceKey === profileArchiveKey || routeSourceKey === profileArchiveKey;
    });
    if (!hasVerifiedTransportForArchive) {
      archiveSourceFeeds.push({
        layer: "native_rss",
        sourceUrl: profilePage.finalUrl,
        feedUrl: null,
        rsshubRoute: null,
      });
    }
  }

  const finalSource: AuthorAvatarSource = avatarUrl ? source : "multi_author_publication";
  const enrichmentLayer = determineEnrichmentLayer(
    effectiveLayer1Kind,
    usedFirecrawl,
    finalArticles.length > 0 || avatarUrl ? "native_signals" : "none"
  );

  // Closed-loop cross-platform identity discovery (Issue #12 v1) — same mechanism as
  // the personal-site path: bio employer claims -> publisher corroboration -> deep-archive
  // recall. Multi-author writers are exactly the cross-platform population (job-changers,
  // multi-media publishers), so the loop must fire here too.
  const crossPlatformEvidence = await runCrossPlatformEmployerDiscovery({
    bio,
    displayName: rawAuthor,
    domain,
    homepageFinalUrl: null,
    sameAs: Array.from(observedSameAs),
    xResumeCursors: params.xResumeCursors,
    xPriorCountedIds: params.xPriorCountedIds,
    deepwalkResumeCursors: params.deepwalkResumeCursors,
    appendArticle: (article) => {
      // finalArticles is already materialized by this point in the multi-author path;
      // append directly with canonical-URL dedupe so cross-platform works actually
      // reach the persisted bibliography rather than only the evidence edge.
      const normalized = normalizeRegistryArticle(article);
      const key = canonicalizeArticleUrlForDedup(normalized.url) || normalized.url;
      if (key && !finalArticles.some((existing) => (canonicalizeArticleUrlForDedup(existing.url) || existing.url) === key)) {
        finalArticles.push(normalized);
      }
    },
    seedSourceFeeds: archiveSourceFeeds,
    fetchedPageUrls,
    nextArchiveUrls,
  });

  // Primary-publisher capability dispatch: the cross-platform loop intentionally skips
  // the seed domain, so publisher adapters never run for an author's OWN primary
  // publisher without this hook. When the seed domain has a capability adapter and a
  // verified author-archive URL exists, walk it with row-level exact verification and
  // merge works with full metadata/provenance.
  if (publisherAuthorProfileUrl && typeof domain === "string" && domain) {
    try {
      // Checkpoint consumption: a persisted deepwalk continuation cursor for this exact
      // adapter+domain means the prior wave truncated — resume there, never restart.
      const primaryResumeCursor: string | null = params.deepwalkResumeCursor ?? null;
      const primaryWalk = await walkPublisherDeepArchive({
        publisherDomain: domain,
        archiveUrl: publisherAuthorProfileUrl,
        authorDisplayName: rawAuthor,
        resumeCursor: primaryResumeCursor,
        ...(typeof params.deadlineMs === "number" ? { deadlineMs: params.deadlineMs } : {}),
      });
      if (primaryWalk) {
        fetchedPageUrls.push(...primaryWalk.fetchedArchivePageUrls);
        for (const work of primaryWalk.works) {
          const normalized = normalizeRegistryArticle({
            title: work.title,
            url: work.url,
            published_at: work.published_at,
            byline_authors: work.authors,
            content_kind: deepWalkContentKind((work as { typename?: string }).typename || ""),
            kind_authoritative: true,
            source_domain: domain,
            evidence_source_url: publisherAuthorProfileUrl,
          });
          const key = canonicalizeArticleUrlForDedup(normalized.url) || normalized.url;
          const existingIdx = finalArticles.findIndex((existing) => (canonicalizeArticleUrlForDedup(existing.url) || existing.url) === key);
          if (key && existingIdx === -1) {
            finalArticles.push(normalized);
          } else if (key && existingIdx >= 0) {
            // Row-level adapter metadata wins over generic card extraction: exact-verified
            // JSON-LD date/title/bylines replace the shallower feed/archive row.
            const prior = finalArticles[existingIdx];
            finalArticles[existingIdx] = {
              ...prior,
              published_at: normalized.published_at || prior.published_at,
              title: normalized.title || prior.title,
              byline_authors: (normalized.byline_authors?.length ?? 0) > 0 ? normalized.byline_authors : prior.byline_authors,
            };
          }
        }
        // Exact-token ledger consumption for the primary path (same invariant as
        // cross-platform): terminal exhaustion consumes the old token with no replacement;
        // truncation with a new cursor consumes the old token and writes exactly one
        // replacement; transient failure with neither preserves the old token. Without
        // this the resumed walk healed the tail but the same token survived forever —
        // an infinite revalidation loop / false partial.
        if (primaryWalk.exhausted || primaryWalk.lastCursor) {
          const consumedPrimaryToken = params.deepwalkTokenByDomain?.get(domain.toLowerCase());
          if (consumedPrimaryToken) params.consumedLedgerTokens?.add(consumedPrimaryToken);
        }
        if (!primaryWalk.exhausted && primaryWalk.lastCursor) {
          nextArchiveUrls.push(`deepwalk://${primaryWalk.adapter}/${domain}?cursor=${encodeURIComponent(primaryWalk.lastCursor)}`);
        } else if (!primaryWalk.exhausted && primaryWalk.works.length > 0) {
          nextArchiveUrls.push(`deepwalk://${primaryWalk.adapter}/${domain}?resume=unknown`);
        }
        // Per-source closure: the primary publisher's adapter walk is itself a source
        // with its own exhaustion state. Recording it as evidence lets the completion
        // invariant require THIS source positive-exhausted — a cursor API closing on an
        // unrelated platform can no longer masquerade as primary-source completion.
        crossPlatformEvidence.push({
          kind: "cross_platform_employer",
          publication: domain,
          publisher_domain: domain,
          claim_text: publisherAuthorProfileUrl,
          claim_source: "primary_publisher_adapter",
          corroboration_url: publisherAuthorProfileUrl,
          // Corroboration is source-identity proof, not recall volume: the walk only runs
          // against an already-verified author-scoped archive URL. An exhausted zero-work
          // source is closed-positive, not open — recall count/exhaustion carry the
          // bibliographic truth as separate fields.
          corroborated: true,
          tense: "current",
          verified_at: new Date().toISOString(),
          recall_work_count: primaryWalk.works.length,
          recall_exhausted: primaryWalk.exhausted,
          recall_failure: primaryWalk.exhausted ? "none" : primaryWalk.failure === "bot_blocked" ? "bot_blocked" : "transient",
        });
      }
    } catch {
      // primary walk failure fails closed — generic recall remains partial evidence
    }
  }

  return finalizeAndPersistAuthorRecord(
    {
      consumedLedgerTokens: params.consumedLedgerTokens,
      requestedDomain: domain,
      requestedAuthor: rawAuthor,
      requestedHandle: normalizeTwitterHandle(params.rawHandle),
      domain,
      displayName: rawAuthor,
      isPersonalSite: false,
      avatarSourceUrl: avatarUrl,
      avatarSource: finalSource,
      avatarLicense,
      avatarAttribution,
      feedUrl,
      profileUrl: publisherAuthorProfileUrl,
      rsshubRoute,
      rsshubRouteSourceUrl,
      sourceFeeds: mergeAuthorSourceFeedReferences(archiveSourceFeeds, layer1.sourceFeeds || []),
      bio,
      sameAs: Array.from(observedSameAs).slice(0, 20),
      articles: enforceAdapterAuthoritativeDomains(finalArticles, rawAuthor).kept,
      fetchedPageUrls,
      nextArchiveUrls,
      crossPlatformEvidence,
      deepDiscoveryCompleted:
        deepDiscoveryCompleted &&
        !nativeProfileAttributionIncomplete &&
        !googleNewsAttributionIncomplete &&
        Boolean(
          !safeArticleUrl ||
            articles.some((article) => directArticleUrlMatchesPersistedWork(article, safeArticleUrl))
        ),
      deepDiscoveryAttempted: deepSearchAttempted,
      enrichmentLayer,
      enrichmentStatus: determineEnrichmentStatus(avatarUrl, countEditorialBibliographyWorks(finalArticles), false, nextArchiveUrls.length > 0),
      // Wikipedia/Wikidata ambiguity only means those encyclopedia identifiers are not
      // trustworthy evidence for this writer. It is not by itself a conflict with the
      // publisher/feed evidence that verified the author.
      identityConflict: false,
      existingAuthorId: params.existingAuthorId,
      directArticleUrl: safeArticleUrl,
      persistToRegistry: true,
    },
    env,
    ctx,
    requestUrl
  );
}

async function enrichPersonalSiteAuthor(
  params: {
    domain: string;
    deadlineMs?: number | null;
    rawAuthor: string;
    rawHandle?: string | null;
    safeArticleUrl: string | null;
    homepagePage: { html: string; finalUrl: string } | null;
    articlePage: { html: string; finalUrl: string } | null;
    signals: ExtractedPageSignals;
    existingAuthorId?: string | null;
    seedProfileUrl?: string | null;
    seedHomepageUrl?: string | null;
    seedFeedUrl?: string | null;
    seedFeedUrls?: ReadonlyArray<string> | null;
    seedArticleUrls?: ReadonlyArray<string> | null;
    substackResumeCursor?: string | null;
    deepwalkResumeCursor?: string | null;
    xResumeCursors?: ReadonlyMap<string, string>;
    deepwalkResumeCursors?: ReadonlyMap<string, string>;
    xPriorCountedIds?: ReadonlySet<string>;
    xTokenByUid?: ReadonlyMap<string, string>;
    deepwalkTokenByDomain?: ReadonlyMap<string, string>;
    consumedLedgerTokens?: Set<string>;
    adapterLedgerUrls?: ReadonlyArray<string>;
  },
  env?: AuthorResolveEnv,
  ctx?: ExecutionContext,
  requestUrl?: string | null
): Promise<AuthorResolvePayload> {
  const { domain, rawAuthor, safeArticleUrl, homepagePage, articlePage, signals } = params;
  let identityConflict = false;

  const distinctNormalizedJsonLdPersonNames = Array.from(new Set(
    signals.jsonLdPersonNames.map((name) => normalizedExactPersonName(name)).filter(Boolean)
  ));
  if (rawAuthor && distinctNormalizedJsonLdPersonNames.length > 1) {
    const normalizedTarget = normalizedExactPersonName(rawAuthor);
    const hasExactTargetPerson = distinctNormalizedJsonLdPersonNames.some(
      (name) => name === normalizedTarget
    );
    if (!hasExactTargetPerson) {
      identityConflict = true;
      capturePostHogEvent(
        env,
        "author_identity_conflict",
        {
          domain,
          reason: "multiple_json_ld_persons_without_target",
          author_hint: rawAuthor || null,
          candidates: signals.jsonLdPersonNames.slice(0, 5),
        },
        ctx
      );
    }
  }
  if (rawAuthor && signals.jsonLdAuthorName && namesConflict(rawAuthor, signals.jsonLdAuthorName)) {
    identityConflict = true;
    capturePostHogEvent(
      env,
      "author_identity_conflict",
      {
        domain,
        reason: "hint_mismatch_json_ld",
        author_hint: rawAuthor,
        resolved_name: signals.jsonLdAuthorName,
        candidates: [rawAuthor, signals.jsonLdAuthorName],
      },
      ctx
    );
  }

  if ((homepagePage || articlePage) && !signals.jsonLdPublisherLogo && !signals.appleTouchIconUrl) {
    capturePostHogEvent(env, "publisher_logo_missing", { domain, is_multi_author: false }, ctx);
  }

  const canonicalOrigin = (() => {
    if (homepagePage?.finalUrl) {
      try {
        return new URL(homepagePage.finalUrl).origin;
      } catch {
        // fallback
      }
    }
    return `https://${domain}`;
  })();

  let avatarUrl: string | null = null;
  let source: AuthorAvatarSource = "none";
  let avatarLicense: AvatarLicense | null = null;
  let avatarAttribution: string | null = null;
  let mastodonDisplayName: string | null = null;
  let verifiedMastodonUrl: string | null = null;
  let wikipediaDisplayName: string | null = null;
  let wikipediaPageUrl: string | null = null;
  let wikipediaBio: string | null = null;

  if (signals.jsonLdAuthorImage) {
    avatarUrl = signals.jsonLdAuthorImage;
    source = "json_ld_author_image";
  } else if (signals.relMeGithubUser) {
    avatarUrl = `https://github.com/${signals.relMeGithubUser}.png?size=200`;
    source = "rel_me_github";
  } else if (signals.jsonLdGithubUser) {
    avatarUrl = `https://github.com/${signals.jsonLdGithubUser}.png?size=200`;
    source = "json_ld_sameas_github";
  } else if (signals.relMeMastodon) {
    const masto = await resolveMastodonAvatar(signals.relMeMastodon);
    if (masto) {
      avatarUrl = masto.avatarUrl;
      mastodonDisplayName = masto.displayName;
      verifiedMastodonUrl = `${signals.relMeMastodon.origin}/@${signals.relMeMastodon.username}`;
      source = "rel_me_mastodon";
    }
  }

  if (!avatarUrl && signals.relMeTwitterHandle) {
    avatarUrl = `https://unavatar.io/x/${signals.relMeTwitterHandle}`;
    source = "rel_me_x";
  }
  if (!avatarUrl && signals.jsonLdTwitterHandle) {
    avatarUrl = `https://unavatar.io/x/${signals.jsonLdTwitterHandle}`;
    source = "json_ld_sameas_x";
  }
  if (!avatarUrl && (signals.twitterCreatorHandle || signals.twitterSiteHandle)) {
    const handle = signals.twitterCreatorHandle || signals.twitterSiteHandle!;
    avatarUrl = `https://unavatar.io/x/${handle}`;
    source = "twitter_creator";
  }
  if (!avatarUrl && signals.githubProfileLinkUser) {
    avatarUrl = `https://github.com/${signals.githubProfileLinkUser}.png?size=200`;
    source = "github_profile_link";
  }
  if (!avatarUrl && signals.htmlAvatarImgUrl) {
    avatarUrl = signals.htmlAvatarImgUrl;
    source = "html_avatar_img";
  }
  if (!avatarUrl && signals.mastodonProfileLink) {
    const masto = await resolveMastodonAvatar(signals.mastodonProfileLink);
    if (masto) {
      avatarUrl = masto.avatarUrl;
      if (!mastodonDisplayName) mastodonDisplayName = masto.displayName;
      verifiedMastodonUrl = `${signals.mastodonProfileLink.origin}/@${signals.mastodonProfileLink.username}`;
      source = "rel_me_mastodon";
    }
  }
  if (!avatarUrl) {
    const wikiCandidates = [
      signals.jsonLdAuthorName,
      rawAuthor,
      signals.displayName,
      signals.ogSiteName,
    ].filter((c): c is string => Boolean(c));
    const wikiLookup = await resolveWikipediaPortrait(wikiCandidates);
    if (wikiLookup.disambiguationCandidates.length > 0) {
      capturePostHogEvent(
        env,
        "author_identity_conflict",
        {
          domain,
          reason: "wikipedia_disambiguation",
          author_hint: rawAuthor || null,
          resolved_name: wikiLookup.result?.displayName || null,
          candidates: wikiLookup.disambiguationCandidates,
        },
        ctx
      );
    }
    if (wikiLookup.result) {
      avatarUrl = wikiLookup.result.avatarUrl;
      wikipediaDisplayName = wikiLookup.result.displayName;
      wikipediaPageUrl = wikiLookup.result.pageUrl;
      wikipediaBio = wikiLookup.result.bio;
      avatarLicense = wikiLookup.result.license;
      avatarAttribution = wikiLookup.result.attribution;
      source = "wikipedia_portrait";
    }
  }
  if (!avatarUrl && signals.twitterProfileLinkHandle) {
    const twAvatarUrl = `https://unavatar.io/x/${signals.twitterProfileLinkHandle}?fallback=false`;
    if (await headCheckImageUrl(twAvatarUrl, EXTERNAL_CHECK_TIMEOUT_MS)) {
      avatarUrl = twAvatarUrl;
      source = "twitter_profile_link";
    }
  }
  if (!avatarUrl && signals.ogImageUrl) {
    if (await headCheckImageUrl(signals.ogImageUrl, EXTERNAL_CHECK_TIMEOUT_MS)) {
      avatarUrl = signals.ogImageUrl;
      source = "og_image";
    }
  }
  if (!avatarUrl) {
    const unavatarDomainUrl = `https://unavatar.io/${encodeURIComponent(domain)}?fallback=false`;
    if (await headCheckImageUrl(unavatarDomainUrl, EXTERNAL_CHECK_TIMEOUT_MS)) {
      avatarUrl = unavatarDomainUrl;
      source = "unavatar_domain";
    }
  }
  if (!avatarUrl && signals.appleTouchIconUrl) {
    avatarUrl = signals.appleTouchIconUrl;
    source = "apple_touch_icon";
  }

  // The explicitly requested writer is the identity being enriched and always outranks
  // site structured data: a misconfigured schema (for example a Ghost homepage naming the
  // site developer as author) is untrusted input that may corroborate the requested writer
  // but must never replace them. Schema casing is only borrowed when it normalizes to the
  // same person; otherwise the requested name stands as-is.
  const requestedDisplayName = (rawAuthor || "").trim();
  const schemaDisplayName = (signals.jsonLdAuthorName || "").trim();
  const corroboratedSchemaName =
    requestedDisplayName &&
    schemaDisplayName &&
    normalizedExactPersonName(schemaDisplayName) === normalizedExactPersonName(requestedDisplayName)
      ? schemaDisplayName
      : "";
  let displayName =
    corroboratedSchemaName ||
    requestedDisplayName ||
    wikipediaDisplayName ||
    schemaDisplayName ||
    mastodonDisplayName ||
    signals.ogSiteName ||
    signals.htmlAvatarImgAlt ||
    signals.displayName ||
    domain;

  const sameAs = new Set<string>([
    ...(signals.jsonLdAuthorUrl ? [signals.jsonLdAuthorUrl] : []),
    ...signals.jsonLdSameAs,
    ...signals.relMeUrls,
    ...(verifiedMastodonUrl ? [verifiedMastodonUrl] : []),
    ...(wikipediaPageUrl ? [wikipediaPageUrl] : []),
    ...(params.seedProfileUrl ? [params.seedProfileUrl] : []),
    ...(params.seedHomepageUrl ? [params.seedHomepageUrl] : []),
  ]);

  const identityLookupName = rawAuthor || displayName;
  const wikidataIdentity = identityLookupName && identityLookupName !== domain
    ? await lookupWikidataAuthorIdentity(identityLookupName, { domain, allowWorkDomainDisambiguation: true })
    : null;
  const currentSiteCorroboratesNotableWorkIdentity = Boolean(
    wikidataIdentity &&
    !wikidataIdentity.ambiguous &&
    (wikidataIdentity.notableWorkWebsites || []).some((url) => {
      try {
        return normalizeRegistryDomain(new URL(url).hostname) === normalizeRegistryDomain(domain);
      } catch {
        return false;
      }
    })
  );
  const notableWorkUrls = currentSiteCorroboratesNotableWorkIdentity
    ? (wikidataIdentity?.notableWorkWebsites || []).filter((url) => {
        try {
          return normalizeRegistryDomain(new URL(url).hostname) !== normalizeRegistryDomain(domain);
        } catch {
          return false;
        }
      })
    : [];
  if (currentSiteCorroboratesNotableWorkIdentity && wikidataIdentity) {
    // The current publication itself is a Wikidata-attributed notable work, so its structured
    // authorship edge is strong cross-platform identity evidence rather than a guessed homepage.
    for (const identityUrl of wikidataIdentity.sameAs) sameAs.add(identityUrl);
  }

  let bio = signals.jsonLdAuthorBio || wikipediaBio || signals.metaDescription || null;
  let feedUrl = signals.feedUrl;
  let rsshubRoute: string | null = null;
  const { articles, append: appendArticle } = createArticleAppender(MAX_RESOLVED_ARTICLES, {
    authorName: displayName,
    isPersonalSite: true,
  });
  const fetchedPageUrls: string[] = [];
  const nextArchiveUrls: string[] = [];
  if (homepagePage) {
    fetchedPageUrls.push(homepagePage.finalUrl);
    nextArchiveUrls.push(
      ...extractPaginationLinksFromHtml(homepagePage.html, homepagePage.finalUrl, domain)
    );
  }

  // Layer 1: RSSHub / RSSHub Radar / Native RSS, Atom & JSON Feed discovery + free iTunes podcast lookup
  const [layer1, personalPodcasts] = await Promise.all([
    discoverAuthorViaLayer1(
      {
        domain,
        authorName: displayName,
        isPersonalSite: true,
        articleUrl: articlePage?.finalUrl || safeArticleUrl,
        articleHtml: articlePage?.html || null,
        homepageUrl: homepagePage?.finalUrl || `${canonicalOrigin}/`,
        homepageHtml: homepagePage?.html || null,
        sameAs: Array.from(sameAs),
      },
      env
    ),
    !looksLikePublicationName(displayName, domain)
      ? fetchFreePodcastEpisodesForAuthor(displayName)
      : Promise.resolve([]),
  ]);

  if (layer1.feedUrl) {
    feedUrl = layer1.feedUrl;
    fetchedPageUrls.push(layer1.feedUrl);
  }
  if (layer1.rsshubRoute) rsshubRoute = layer1.rsshubRoute;
  if (!avatarUrl && layer1.avatarUrl) {
    avatarUrl = layer1.avatarUrl;
    source = layer1.layer === "rsshub" ? "rsshub_feed" : "native_rss_feed";
  }
  if (!bio && layer1.bio) bio = layer1.bio;
  for (const a of layer1.articles) {
    appendArticle({
      title: a.title,
      url: a.url,
      published_at: a.published_at,
      summary: a.summary,
      source_domain: extractArticleOwnDomain(a.url, domain),
      source_name: a.source_name || (displayName !== domain ? displayName : domain),
      cover_image_url: a.cover_image_url,
      content_kind: a.content_kind,
      audio_url: a.audio_url ?? null,
    });
  }

  const seedNativeFeedUrls = Array.from(new Set([
    params.seedFeedUrl || "",
    ...(params.seedFeedUrls || []),
  ].map((url) => String(url || "").trim()).filter(Boolean))).slice(0, 5);
  const seedNativeFeeds = await fetchVerifiedSeedNativeFeeds(
    seedNativeFeedUrls,
    displayName,
    true,
    layer1.feedUrl
  );
  const seedSourceFeeds: AuthorSourceFeedReference[] = [];
  for (const seedNativeFeed of seedNativeFeeds) {
    const seedChannelMetadataIsAuthor = feedChannelMetadataBelongsToAuthor(seedNativeFeed, rawAuthor);
    if (!feedUrl) feedUrl = seedNativeFeed.feedUrl;
    if (!bio && seedChannelMetadataIsAuthor && seedNativeFeed.bio) bio = seedNativeFeed.bio;
    if (!avatarUrl && seedChannelMetadataIsAuthor && seedNativeFeed.avatarUrl) {
      avatarUrl = seedNativeFeed.avatarUrl;
      source = "native_rss_feed";
    }
    fetchedPageUrls.push(seedNativeFeed.feedUrl);
    seedSourceFeeds.push({
      layer: "native_rss",
      sourceUrl: params.seedHomepageUrl || params.seedProfileUrl || null,
      feedUrl: seedNativeFeed.feedUrl,
      rsshubRoute: null,
    });
    for (const a of seedNativeFeed.articles) {
      appendArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, domain),
        source_name: a.source_name || (displayName !== domain ? displayName : domain),
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        evidence_url: seedNativeFeed.feedUrl,
        evidence_source_url: seedNativeFeed.feedUrl,
      });
    }
  }

  const migrationFeeds = await discoverVerifiedAuthorMigrationFeeds(homepagePage, domain, displayName);
  for (const migration of migrationFeeds) {
    sameAs.add(migration.sourceUrl);
    seedSourceFeeds.push({
      layer: "native_rss",
      sourceUrl: migration.sourceUrl,
      feedUrl: migration.feed.feedUrl,
      rsshubRoute: null,
    });
    if (!feedUrl) feedUrl = migration.feed.feedUrl;
    fetchedPageUrls.push(migration.feed.feedUrl);
    for (const a of migration.feed.articles) {
      appendArticle({
        title: a.title,
        url: a.url,
        published_at: a.published_at,
        summary: a.summary,
        source_domain: extractArticleOwnDomain(a.url, domain),
        source_name: a.source_name || migration.feed.title || displayName,
        cover_image_url: a.cover_image_url,
        content_kind: a.content_kind,
        audio_url: a.audio_url ?? null,
        evidence_url: migration.feed.feedUrl,
        evidence_source_url: migration.feed.feedUrl,
      });
    }
  }

  // Wikidata notable-work edges are a curated cross-platform source registry for author-run
  // periodicals. Harvest only sites whose own feed independently proves the same target author;
  // this recalls historical archives such as a prior blog without treating Wikidata alone as truth.
  for (const notableWorkUrl of notableWorkUrls.slice(0, 3)) {
    const notableHarvest = await harvestVerifiedNotableWorkSite(
      {
        authorName: identityLookupName,
        siteUrl: notableWorkUrl,
        currentDomain: domain,
      },
      env
    );
    if (!notableHarvest) continue;
    sameAs.add(notableHarvest.sourceUrl);
    seedSourceFeeds.push(...notableHarvest.sourceFeeds);
    fetchedPageUrls.push(...notableHarvest.fetchedUrls);
    nextArchiveUrls.push(...notableHarvest.nextArchiveUrls);
    if (!feedUrl) feedUrl = notableHarvest.feedUrl;
    for (const article of notableHarvest.articles) appendArticle(article);
  }

  // Supplement the current site's HTML article index when that site itself did not yield a full
  // first page. Cross-platform migration feeds must not crowd out the original archive: twenty
  // posts on a migrated newsletter do not prove that the prior site archive was covered.
  // Transactional adapter-ledger consumption (queue-side exact resume). Single owner per
  // token, domain-keyed by the token's own host: WP/Ghost/Substack continuation tokens are
  // consumed HERE during enrichment — never deferred to bottom-scroll, never re-driven by
  // discovery-time resume cursors. Invalidation is state-replacement: the original token
  // leaves the ledger exactly once when the fetch produces terminal proof (exhaustion),
  // a replacement continuation, or a definitive negative (404/410 — dead endpoints must not
  // retry forever); transient failure (429/5xx/timeout) preserves the original token.
  if (Array.isArray(params.adapterLedgerUrls) && params.adapterLedgerUrls.length > 0) {
    const consumptionDeadlineMs = typeof params.deadlineMs === "number" ? params.deadlineMs : null;
    for (const token of params.adapterLedgerUrls.slice(0, 8)) {
      if (consumptionDeadlineMs !== null && Date.now() >= consumptionDeadlineMs) break;
      let tokenHost = domain;
      try {
        tokenHost = normalizeRegistryDomain(new URL(token).hostname) || domain;
      } catch {
        // malformed tokens fall back to the primary domain context
      }
      try {
        const consumed = await fetchIncrementalArchivePage(token, {
          authorId: params.existingAuthorId || "",
          authorName: displayName,
          domain: tokenHost,
          isPersonalSite: true,
          ...(consumptionDeadlineMs !== null ? { deadlineMs: consumptionDeadlineMs } : {}),
        }, env);
        if (!consumed) continue;
        if (classifyAdapterTokenConsumption(consumed) === "keep") continue;
        if (classifyAdapterTokenConsumption(consumed) === "consume_terminal") {
          params.consumedLedgerTokens?.add(token);
          continue;
        }
        for (const row of consumed.articles || []) {
          appendArticle(row as ResolvedAuthorArticle);
        }
        const rawNext = Array.isArray(consumed.discoveredNextUrls) ? consumed.discoveredNextUrls : [];
        // No-forward-progress preservation: if the walk re-ledgered the SAME token (sustained
        // failure at the resume cursor), the original token must survive byte-identically —
        // consuming it here would silently lose transient continuation state.
        if (rawNext.includes(token)) {
          continue;
        }
        const replacements = rawNext.filter((u) => u && u !== token);
        // Terminal drain or replacement — either way the original token leaves the ledger exactly once.
        params.consumedLedgerTokens?.add(token);
        for (const replacement of replacements) {
          if (!nextArchiveUrls.includes(replacement)) nextArchiveUrls.push(replacement);
        }
        if (Array.isArray(consumed.articles) && consumed.articles.length > 0) fetchedPageUrls.push(token);
      } catch {
        // consumption failure keeps the token — fail closed, no evidence invented
      }
    }
  }


  // Deep rediscovery suppression: when this run drained or still holds adapter continuation
  // tokens, the continuation chain owns deep pagination state exactly — restarting a page-1
  // WP/Ghost/Substack walk would duplicate already-fetched pages and churn the ledger. Fresh
  // shallow discovery resumes naturally once the chain is exhausted.
  // Host-scoped suppression: deep restart is suppressed only when an active adapter
  // token belongs to THIS host — foreign-host tokens never suppress the primary host's
  // own discovery.
  const adapterChainActive = (Array.isArray(params.adapterLedgerUrls) ? params.adapterLedgerUrls : []).some((token) => {
    try {
      return normalizeRegistryDomain(new URL(token).hostname) === normalizeRegistryDomain(domain);
    } catch {
      return false;
    }
  });
  const htmlArchiveEvidenceUrls = new Set<string>();
  const htmlIndex = adapterChainActive
    ? { articles: [], fetchedUrls: [], nextArchiveUrls: [] }
    : await discoverHtmlIndexArticlesWithPagination(
    canonicalOrigin,
    homepagePage,
    signals.indexPageUrls,
    domain,
    displayName !== domain ? displayName : null,
    { isPersonalSite: true, authorName: displayName, resumeCursor: params.substackResumeCursor ?? null }
  );
  fetchedPageUrls.push(...htmlIndex.fetchedUrls);
  nextArchiveUrls.push(...htmlIndex.nextArchiveUrls);
  for (const a of htmlIndex.articles) {
    const evidenceUrl = a.evidence_source_url || a.evidence_url || null;
    if (evidenceUrl) htmlArchiveEvidenceUrls.add(evidenceUrl);
    appendArticle(a);
  }

  for (const verifiedSeedArticle of await verifySeedXArticleUrls(params.seedArticleUrls)) {
    appendArticle(verifiedSeedArticle);
  }

  // Append verified free Apple iTunes podcast episodes
  for (const ep of personalPodcasts) appendArticle(ep);

  // Layer 2: Firecrawl Cloud v2 fallback ONLY when missing avatar OR < 20 textual works (0 credits when the textual bibliography already reaches 20 + avatar)
  const personalLayer1Complete =
    layer1.layer !== "none" && Boolean(avatarUrl) && countEditorialBibliographyWorks(articles) >= FIRECRAWL_TRIGGER_MIN_ARTICLES;
  let usedFirecrawl = false;
  let deepSearchAttempted = false;
  let deepDiscoveryCompleted = false;
  if (
    !personalLayer1Complete &&
    shouldTriggerFirecrawlFallback({ avatarUrl, articlesCount: countEditorialBibliographyWorks(articles) }) &&
    isFirecrawlConfigured(env)
  ) {
    const fc = await enrichAuthorViaFirecrawl(
      {
        authorName: displayName,
        domain,
        isPersonalSite: true,
        articleUrl: safeArticleUrl,
        profileUrl: homepagePage?.finalUrl || `${canonicalOrigin}/`,
        bio,
        existingAvatarUrl: avatarUrl,
        existingArticlesCount: countEditorialBibliographyWorks(articles),
        fetchedPageUrls,
        existingArticleUrls: articles.map((a) => a.url),
      },
      env
    );
    if (fc.usedFirecrawl) {
      usedFirecrawl = true;
      deepSearchAttempted =
        fc.endpointsUsed.includes("search") && fc.archiveContinuationAttempted === true;
      deepDiscoveryCompleted = didFirecrawlDeepSearchSucceed(fc);
      fetchedPageUrls.push(...fc.fetchedPageUrls);
      nextArchiveUrls.push(...fc.nextArchiveUrls);
      if (!avatarUrl && fc.avatarUrl) {
        avatarUrl = fc.avatarUrl;
        source = fc.avatarSource ?? "firecrawl_scrape";
      }
      if (!bio && fc.bio) bio = fc.bio;
      if (!feedUrl && fc.feedUrl) feedUrl = fc.feedUrl;
      if (displayName === domain && fc.displayName) displayName = fc.displayName;
      for (const u of fc.sameAs) sameAs.add(u);
      for (const a of fc.articles) appendArticle(a);
    }
  }

  // Universal Google News RSS fallback ONLY if neither feed nor HTML nor Firecrawl found articles;
  // candidates still require deterministic/Jev attribution verification.
  if (!feedUrl && articles.length === 0 && isGoogleNewsRecallEnabled(env)) {
    const newsArticles = await fetchGoogleNewsRssArticles(
      displayName,
      null,
      undefined,
      null,
      24,
      env,
      createGoogleNewsDecodeBudget(8)
    );
    const verifiedNews = await verifyGoogleNewsRecallCandidates(env, newsArticles.slice(0, 16), {
      authorName: displayName,
      primaryDomain: domain,
      bio,
      knownTitles: articles.slice(0, 5).map((article) => article.title),
    });
    for (const a of verifiedNews.accepted) appendArticle(a);
  }

  // Cross-platform identity discovery MUST run before finalArticles materialization:
  // appendArticle mutates `articles`, and works discovered after the array is snapshotted
  // would silently drop from persistence — fragmenting one natural person by seed path.
  const crossPlatformEvidence = await runCrossPlatformEmployerDiscovery({
    bio,
    displayName,
    domain,
    deadlineMs: params.deadlineMs ?? null,
    homepageFinalUrl: homepagePage?.finalUrl || null,
    sameAs: Array.from(sameAs),
    appendArticle,
    seedSourceFeeds,
    fetchedPageUrls,
    nextArchiveUrls,
    xResumeCursors: params.xResumeCursors,
    xPriorCountedIds: params.xPriorCountedIds,
    deepwalkResumeCursors: params.deepwalkResumeCursors,
    xTokenByUid: params.xTokenByUid,
    deepwalkTokenByDomain: params.deepwalkTokenByDomain,
    consumedLedgerTokens: params.consumedLedgerTokens,
  });

  // Bounded `<head>` `og:image` / `twitter:image` cover thumbnail backfill for text-only feeds
  const finalArticles = await backfillMissingArticleCovers(articles, {
    maxProbes: COVER_BACKFILL_MAX_PROBES,
    timeoutMs: COVER_BACKFILL_TIMEOUT_MS,
  });

  if (!avatarLicense) {
    avatarLicense = inferDefaultAvatarLicense(source);
  }

  if (!avatarUrl) {
    capturePostHogEvent(
      env,
      "author_avatar_missing",
      { domain, display_name: displayName, same_as_count: sameAs.size },
      ctx
    );
  }
  if (!feedUrl) {
    capturePostHogEvent(
      env,
      "author_feed_fetch_failed",
      { domain, display_name: displayName, fallback_articles_count: finalArticles.length },
      ctx
    );
  }

  const transportSourceKeys = new Set(
    [...(layer1.sourceFeeds || []), ...seedSourceFeeds]
      .flatMap((sourceFeed) => [sourceFeed.sourceUrl, sourceFeed.feedUrl, sourceFeed.rsshubRouteSourceUrl])
      .map((url) => url ? canonicalArticleMatchKey(url) : "")
      .filter((url) => Boolean(url))
  );
  for (const archiveUrl of Array.from(htmlArchiveEvidenceUrls).slice(0, 3)) {
    const archiveKey = canonicalArticleMatchKey(archiveUrl);
    if (!archiveKey || transportSourceKeys.has(archiveKey)) continue;
    const hasSurvivingArchiveWork = finalArticles.some((article) =>
      (article.evidence_source_url || article.evidence_url ? canonicalArticleMatchKey(article.evidence_source_url || article.evidence_url || "") : "") === archiveKey
    );
    if (!hasSurvivingArchiveWork) continue;
    seedSourceFeeds.push({
      layer: "native_rss",
      sourceUrl: archiveUrl,
      feedUrl: null,
      rsshubRoute: null,
    });
    transportSourceKeys.add(archiveKey);
  }

  const enrichmentLayer = determineEnrichmentLayer(
    layer1.layer,
    usedFirecrawl,
    homepagePage || articlePage || avatarUrl ? "native_signals" : "none"
  );

  // Schema-driven identity conflicts are resolved — not merely suppressed — when the
  // harvest itself rests on explicit first-party per-item bylines naming the requested
  // writer: poisoned or misconfigured structured data (for example a Ghost homepage naming
  // the site developer) is outvoted by the publication's own article-level authorship
  // records. Owner-attributed articles never count here because they derive from the very
  // ownership evidence the conflict calls into question; only explicit byline_authors do.
  if (identityConflict && rawAuthor) {
    const normalizedTarget = normalizedExactPersonName(rawAuthor);
    const explicitTargetBylineWorks = finalArticles.filter((article) =>
      (article.byline_authors || []).some((name) => normalizedExactPersonName(name) === normalizedTarget)
    );
    const explicitConflictingBylineWorks = finalArticles.filter((article) =>
      (article.byline_authors || []).length > 0 &&
      !(article.byline_authors || []).some((name) => normalizedExactPersonName(name) === normalizedTarget)
    );
    if (explicitTargetBylineWorks.length >= 3 && explicitConflictingBylineWorks.length === 0) {
      capturePostHogEvent(
        env,
        "author_identity_conflict_resolved_by_byline_evidence",
        { domain, author_hint: rawAuthor, exact_byline_works: explicitTargetBylineWorks.length },
        ctx
      );
      identityConflict = false;
    }
  }

  // Closed-loop cross-platform identity discovery (Issue #12 v1 scope): parse
  // employer/publication claims from the author-owned bio, corroborate each candidate
  // against the publisher's own archive surface with exact-name role evidence, and
  // persist the evidence edges. Aggregation/social pages never close the loop — only
  // author-owned claims corroborated by publisher archives (or vice versa) do.
  return finalizeAndPersistAuthorRecord(
    {
      requestedDomain: domain,
      requestedAuthor: rawAuthor,
      requestedHandle: normalizeTwitterHandle(params.rawHandle),
      domain,
      displayName,
      isPersonalSite: true,
      crossPlatformEvidence,
      avatarSourceUrl: avatarUrl,
      avatarSource: source,
      avatarLicense,
      avatarAttribution,
      feedUrl,
      profileUrl: homepagePage?.finalUrl || `${canonicalOrigin}/`,
      rsshubRoute,
      sourceFeeds: mergeAuthorSourceFeedReferences([...(layer1.sourceFeeds || []), ...seedSourceFeeds], []),
      bio,
      sameAs: Array.from(sameAs).slice(0, 25),
      articles: finalArticles,
      fetchedPageUrls,
      nextArchiveUrls,
      deepDiscoveryCompleted,
      deepDiscoveryAttempted: deepSearchAttempted,
      enrichmentLayer,
      enrichmentStatus: determineEnrichmentStatus(avatarUrl, countEditorialBibliographyWorks(finalArticles), false, nextArchiveUrls.length > 0),
      identityConflict,
      existingAuthorId: params.existingAuthorId,
      directArticleUrl: safeArticleUrl,
      persistToRegistry: true,
    },
    env,
    ctx,
    requestUrl
  );
}

// ============================================================================
// Unified Cold-Miss / Queue / Manual Enrichment Entry Point
// ============================================================================

export async function enrichAuthorAndPersist(
  params: {
    domain: string;
    authorName?: string | null;
    handle?: string | null;
    articleUrl?: string | null;
    profileUrl?: string | null;
    homepageUrl?: string | null;
    feedUrl?: string | null;
    seedFeedUrls?: ReadonlyArray<string> | null;
    seedArticleUrls?: ReadonlyArray<string> | null;
    existingAuthorId?: string | null;
    /** Invocation wall-clock deadline (epoch ms). Pagination loops must stop starting
     *  new page work once crossed so the chunk can persist its checkpoint and exit
     *  before the Cloudflare Queue consumer 15-minute limit. */
    deadlineMs?: number | null;
  },
  env?: AuthorResolveEnv,
  ctx?: ExecutionContext,
  requestUrl?: string | null
): Promise<AuthorResolvePayload> {
  const enrichmentDeadlineMs = typeof params.deadlineMs === "number" ? params.deadlineMs : null;
  const domain = normalizeDomain(params.domain, params.articleUrl);
  if (!domain) {
    throw new Error("A valid public domain or url is required.");
  }
  const rawAuthor = (params.authorName || "").trim();
  const rawHandle = params.handle ?? null;
  const rawArticleUrl = params.articleUrl ?? null;

  // Checkpoint-driven continuation: the persisted ledger carries the exact substack
  // cursor where the prior wave truncated. Revalidation must resume AT that cursor —
  // re-running first-round discovery from page 0 is not continuation, it is a restart.
  const resumeLedgerRecord = env?.CONTENT_BUCKET
    ? (
        await lookupAuthorRegistry(env, {
          authorId: params.existingAuthorId,
          domain,
          authorName: rawAuthor || null,
          handle: rawHandle,
        })
      ).record
    : null;
  // Substack archive ledger tokens are owned by the adapter consumption pass below —
  // extracting an independent resume cursor here would double-drive the same continuation.
  const existingSubstackResumeCursor: string | null = null;
  // Plain adapter HTTP ledger tokens (WP REST / Ghost Content API / Substack archive):
  // structurally consumable continuation state that queue enrichment MUST drain
  // transactionally — leaving them for bottom-scroll alone hot-chains identical
  // enrichment up to the depth cap without draining anything.
  // Single-owner rule: every plain adapter token (WP/Ghost/Substack archive) is consumed
  // exclusively by the transactional consumption pass, keyed by the token's OWN host —
  // never re-driven by discovery-time resume cursors (which would double-consume) and never
  // fetched under the enrichment's primary domain (which would drop foreign-host rows).
  const existingAdapterLedgerUrls: string[] = [];
  const existingAdapterTokenHost = new Map<string, string>();
  for (const entry of (Array.isArray(resumeLedgerRecord?.next_archive_urls) ? resumeLedgerRecord.next_archive_urls : [])) {
    if (typeof entry !== "string") continue;
    if (!/\/wp-json\/wp\/v2\/posts(?:\?|$)|\/ghost\/api\/content\/posts(?:\?|$)|\/api\/v1\/archive(?:\?|$)/.test(entry)) continue;
    try {
      existingAdapterTokenHost.set(entry, normalizeRegistryDomain(new URL(entry).hostname));
      existingAdapterLedgerUrls.push(entry);
    } catch {
      // malformed tokens are not consumable continuations
    }
  }
  const existingDeepwalkTokenByDomain = new Map<string, string>();
  const existingDeepwalkResumeCursors = (() => {
    const cursors = new Map<string, string>();
    const ledger = Array.isArray(resumeLedgerRecord?.next_archive_urls)
      ? resumeLedgerRecord.next_archive_urls
      : [];
    for (const entry of ledger) {
      if (typeof entry !== "string") continue;
      const m = /^deepwalk:\/\/[^/]+\/([^?]+)\?cursor=(.+)$/.exec(entry);
      if (m) {
        cursors.set(m[1].toLowerCase(), decodeURIComponent(m[2]));
        existingDeepwalkTokenByDomain.set(m[1].toLowerCase(), entry);
      }
    }
    return cursors;
  })();
  const existingXTokenByUid = new Map<string, string>();
  const existingXResumeCursors = (() => {
    const cursors = new Map<string, string>();
    const ledger = Array.isArray(resumeLedgerRecord?.next_archive_urls)
      ? resumeLedgerRecord.next_archive_urls
      : [];
    for (const entry of ledger) {
      if (typeof entry !== "string") continue;
      const m = /^x-articles:\/\/id:(\d+)\/articles\?cursor=(.+)$/.exec(entry);
      if (m) {
        cursors.set(m[1], decodeURIComponent(m[2]));
        existingXTokenByUid.set(m[1], entry);
      }
    }
    return cursors;
  })();
  // Consumed structured continuation tokens: when a resumed walk produces a terminal or
  // replacement-cursor result, the exact original token string must leave the ledger —
  // otherwise mergePaginationLedgers unions it back in forever and the ledger never drains.
  const consumedLedgerTokens = new Set<string>();
  // Resumed X walks only see the tail beyond their checkpoint: count-correctness proof
  // needs the union of already-persisted verified article entity ids + newly walked keys.
  const existingXPriorCountedIds = new Set<string>();
  for (const row of Array.isArray(resumeLedgerRecord?.articles) ? resumeLedgerRecord.articles : []) {
    const entityId = (row as { x_article_id?: string }).x_article_id;
    if ((row as { x_article_verified?: boolean }).x_article_verified === true && typeof entityId === "string" && entityId) {
      existingXPriorCountedIds.add(entityId);
    }
  }

  if (isXHost(domain)) {
    return enrichXAuthor(
      {
        deadlineMs: enrichmentDeadlineMs,
        rawAuthor,
        rawHandle,
        rawArticleUrl,
        existingAuthorId: params.existingAuthorId,
        consumedLedgerTokens,
        xTokenByUid: existingXTokenByUid,
        xPriorCountedIds: existingXPriorCountedIds,
        seedFeedUrl: params.feedUrl || null,
        seedFeedUrls: params.seedFeedUrls || [],
        seedArticleUrls: params.seedArticleUrls || [],
      },
      env,
      ctx,
      requestUrl
    );
  }



  if (isMultiTenantUgcHost(domain)) {
    const existingUgcRegistryRecord = env?.CONTENT_BUCKET
      ? (
          await lookupAuthorRegistry(env, {
            authorId: params.existingAuthorId,
            domain,
            authorName: rawAuthor || null,
            handle: rawHandle,
          })
        ).record
      : null;
    return enrichMultiAuthorWriter(
      {
        domain,
        deadlineMs: enrichmentDeadlineMs,
        rawAuthor,
        rawHandle,
        rawArticleUrl,
        existingAuthorId: params.existingAuthorId,
        existingProfileUrl: existingUgcRegistryRecord?.profile_url || null,
        existingSameAs: existingUgcRegistryRecord?.same_as || [],
        existingSourceFeeds: existingUgcRegistryRecord?.source_feeds || [],
        seedProfileUrl: params.profileUrl || null,
        seedHomepageUrl: params.homepageUrl || null,
        seedFeedUrl: params.feedUrl || null,
        seedFeedUrls: params.seedFeedUrls || [],
        seedArticleUrls: params.seedArticleUrls || [],
        substackResumeCursor: existingSubstackResumeCursor,
        deepwalkResumeCursor: existingDeepwalkResumeCursors.get(domain.toLowerCase()) ?? null,
        xResumeCursors: existingXResumeCursors,
        deepwalkResumeCursors: existingDeepwalkResumeCursors,
        xTokenByUid: existingXTokenByUid,
        deepwalkTokenByDomain: existingDeepwalkTokenByDomain,
        consumedLedgerTokens,
        xPriorCountedIds: existingXPriorCountedIds,
        adapterLedgerUrls: existingAdapterLedgerUrls,
      },
      env,
      ctx,
      requestUrl
    );
  }

  const existingRegistryRecord = env?.CONTENT_BUCKET
    ? (
        await lookupAuthorRegistry(env, {
          authorId: params.existingAuthorId,
          domain,
          authorName: rawAuthor || null,
          handle: rawHandle,
        })
      ).record
    : null;
  const existingSameAs = Array.isArray(existingRegistryRecord?.same_as)
    ? existingRegistryRecord.same_as
    : [];

  const existingProfileUrl =
    existingRegistryRecord?.profile_url ??
    existingSameAs.find(
      (url) =>
        normalizeRegistryDomain(url) === domain && isAuthorScopedFeedUrl(url, rawAuthor)
    ) ??
    null;

  const catalogStats = await countDistinctCatalogAuthorsForDomain(env, domain);
  if (catalogStats.distinctCount >= 2) {
    return enrichMultiAuthorWriter(
      {
        domain,
        deadlineMs: enrichmentDeadlineMs,
        rawAuthor,
        rawArticleUrl,
        existingAuthorId: params.existingAuthorId,
        existingProfileUrl,
        existingSameAs,
        existingSourceFeeds: existingRegistryRecord?.source_feeds || [],
        seedProfileUrl: params.profileUrl || null,
        seedHomepageUrl: params.homepageUrl || null,
        seedFeedUrl: params.feedUrl || null,
        seedFeedUrls: params.seedFeedUrls || [],
        seedArticleUrls: params.seedArticleUrls || [],
        substackResumeCursor: existingSubstackResumeCursor,
        deepwalkResumeCursor: existingDeepwalkResumeCursors.get(domain.toLowerCase()) ?? null,
        xResumeCursors: existingXResumeCursors,
        deepwalkResumeCursors: existingDeepwalkResumeCursors,
        xTokenByUid: existingXTokenByUid,
        deepwalkTokenByDomain: existingDeepwalkTokenByDomain,
        consumedLedgerTokens,
        adapterLedgerUrls: existingAdapterLedgerUrls,
        xPriorCountedIds: existingXPriorCountedIds,
      },
      env,
      ctx,
      requestUrl
    );
  }

  const homepageUrl = `https://${domain}/`;
  const safeArticleUrl = normalizeSafeArticleUrl(rawArticleUrl, domain);
  const shouldFetchArticle = Boolean(safeArticleUrl && safeArticleUrl !== homepageUrl);

  const [homepagePage, articlePage] = await Promise.all([
    fetchHomepageWithFallback(domain),
    shouldFetchArticle && safeArticleUrl
      ? fetchHtmlWithTimeout(safeArticleUrl)
      : Promise.resolve(null),
  ]);

  if (!homepagePage && !articlePage) {
    capturePostHogEvent(
      env,
      "author_discovery_failed",
      { domain, article_url: safeArticleUrl, author_hint: rawAuthor || null },
      ctx
    );
  }

  let signals = emptySignals();
  let homepageSignals: ExtractedPageSignals | null = null;
  let articleSignals: ExtractedPageSignals | null = null;

  if (homepagePage) {
    homepageSignals = extractSignalsFromHtml(homepagePage.html, homepagePage.finalUrl, rawAuthor);
    signals = homepageSignals;
  }
  if (articlePage) {
    articleSignals = extractSignalsFromHtml(articlePage.html, articlePage.finalUrl, rawAuthor);
    signals = mergeSignals(signals, articleSignals);
  }

  let rssDistinctAuthors: string[] = [];
  const candidateFeedForCardinality = signals.feedUrl;
  // Always probe first-party feed authorship when a feed exists, even when the requested
  // author already matches the site brand: brand matches can themselves derive from poisoned
  // or misconfigured structured data (for example a Ghost default "author" naming the site
  // developer rather than the writer), and the feed's per-item bylines are the only
  // independent first-party evidence that can contradict them. One cheap probe prevents a
  // self-confirming wrong-owner attribution loop.
  let rssProbeFailed = false;
  if (candidateFeedForCardinality) {
    const probe = await probeRssFeedAuthorCardinality(candidateFeedForCardinality, domain);
    rssDistinctAuthors = probe.authors;
    rssProbeFailed = !probe.probeOk;
  }

  const classification = classifySiteAsMultiAuthor({
    domain,
    rawAuthor,
    catalogDistinctAuthors: catalogStats.matchingAuthors,
    rssDistinctAuthors,
    rssProbeFailed,
    homepageSignals,
    articleSignals,
  });

  if (classification.isMultiAuthor) {
    return enrichMultiAuthorWriter(
      {
        domain,
        deadlineMs: enrichmentDeadlineMs,
        rawAuthor,
        rawArticleUrl,
        preFetchedArticlePage: articlePage,
        existingAuthorId: params.existingAuthorId,
        existingProfileUrl,
        existingSameAs,
        existingSourceFeeds: existingRegistryRecord?.source_feeds || [],
        seedProfileUrl: params.profileUrl || null,
        seedHomepageUrl: params.homepageUrl || null,
        seedFeedUrl: params.feedUrl || null,
        seedFeedUrls: params.seedFeedUrls || [],
        seedArticleUrls: params.seedArticleUrls || [],
        substackResumeCursor: existingSubstackResumeCursor,
        deepwalkResumeCursor: existingDeepwalkResumeCursors.get(domain.toLowerCase()) ?? null,
        xResumeCursors: existingXResumeCursors,
        deepwalkResumeCursors: existingDeepwalkResumeCursors,
        xTokenByUid: existingXTokenByUid,
        deepwalkTokenByDomain: existingDeepwalkTokenByDomain,
        consumedLedgerTokens,
        adapterLedgerUrls: existingAdapterLedgerUrls,
        xPriorCountedIds: existingXPriorCountedIds,
      },
      env,
      ctx,
      requestUrl
    );
  }

  return enrichPersonalSiteAuthor(
    {
      domain,
      deadlineMs: enrichmentDeadlineMs,
      rawAuthor,
      rawHandle,
      safeArticleUrl,
      homepagePage,
      articlePage,
      signals,
      existingAuthorId: params.existingAuthorId,
      seedProfileUrl: params.profileUrl || null,
      seedHomepageUrl: params.homepageUrl || null,
      seedFeedUrl: params.feedUrl || null,
      seedFeedUrls: params.seedFeedUrls || [],
      seedArticleUrls: params.seedArticleUrls || [],
      substackResumeCursor: existingSubstackResumeCursor,
      consumedLedgerTokens,
      adapterLedgerUrls: existingAdapterLedgerUrls,
    },
    env,
    ctx,
    requestUrl
  );
}

// ============================================================================
// HTTP Handlers & Async Queue Consumer
// ============================================================================

/**
 * `GET /v1/authors/:authorId` — O(1) <100ms Author Registry read with Stale-While-Revalidate.
 */
export async function handleAuthorById(
  request: Request,
  rawAuthorId: string,
  ctx?: ExecutionContext,
  env?: AuthorResolveEnv
): Promise<Response> {
  const authorId = decodeURIComponent(rawAuthorId || "").trim().toLowerCase();
  if (!authorId || !/^[a-z0-9-]{8,64}$/.test(authorId)) {
    return Response.json(
      { code: "INVALID_AUTHOR_ID", message: "A valid author_id path parameter is required." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const lookup = await lookupAuthorRegistry(env, { authorId });
  if (!lookup.hit || !lookup.record) {
    return Response.json(
      { code: "AUTHOR_NOT_FOUND", message: `Author ${authorId} not found in registry.` },
      { status: 404, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (lookup.didAutoHeal && env?.CONTENT_BUCKET) {
    await saveAuthorRegistryRecord(env, lookup.record, { ctx });
  }

  if (lookup.isStale) {
    const enqueuePromise = enqueueAuthorEnrichJob(
      env,
      {
        authorId: lookup.record.author_id,
        domain: lookup.record.domain,
        authorName: lookup.record.display_name,
        trigger: "stale_revalidate",
        forceRefresh: true,
      },
      ctx
    ).catch(() => {});
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(enqueuePromise);
    } else {
      await enqueuePromise;
    }
    const stalePayload = formatRegistryRecordAsPayload(lookup.record, {
      requestUrl: request.url,
      env,
      fromCache: true,
      staleWhileRevalidate: true,
    });
    return buildAuthorJsonResponse(stalePayload, "STALE");
  }

  await enqueueIncompleteAuthorRevalidation(lookup.record, env, ctx);

  const freshPayload = formatRegistryRecordAsPayload(lookup.record, {
    requestUrl: request.url,
    env,
    fromCache: true,
    staleWhileRevalidate: false,
  });
  return buildAuthorJsonResponse(freshPayload, "HIT");
}

/**
 * Extensible single-page archive fetcher used during incremental bottom-scroll pagination.
 * Supports RSS/Atom/JSON Feed archive pages (via Layer 1 `parseFeedDocument`) and HTML archive
 * pages (with automatic `rel="next"` / `?page=N+1` pagination discovery).
 * Designed as a clean plug-in seam for Firecrawl v2 incremental archive scraping.
 */

// Single-owner adapter-ledger consumption decision, exported for regression tests:
// - definitive negatives (404/410) consume the token terminally with no replacement
// - successful fetch consumes exactly once; replacements re-enter the ledger
// - transient failure (429/5xx/timeout/network) preserves the original token
export function classifyAdapterTokenConsumption(result: { method: string; failureStatus?: number } | null): "consume" | "consume_terminal" | "keep" {
  if (!result) return "keep";
  if (result.method === "failed") {
    return (result.failureStatus === 404 || result.failureStatus === 410) ? "consume_terminal" : "keep";
  }
  return "consume";
}

export async function fetchIncrementalArchivePage(
  pageUrl: string,
  context: {
    authorId: string;
    authorName: string;
    domain: string;
    isPersonalSite: boolean;
    deadlineMs?: number | null;
  },
  env?: AuthorResolveEnv
): Promise<IncrementalArchiveFetchResult> {
  const cleanUrl = (pageUrl || "").trim();
  if (!cleanUrl.startsWith("http://") && !cleanUrl.startsWith("https://")) {
    return {
      pageUrl: cleanUrl,
      finalUrl: cleanUrl,
      articles: [],
      discoveredNextUrls: [],
      method: "failed",
    };
  }

  if (/\/api\/v1\/archive(?:\?|$)/.test(cleanUrl)) {
    // Substack machine-readable cursor continuation: the ledger token IS the exact
    // unconsumed cursor. Consume it as a cursor-resumed walk — never HTML extraction,
    // never a restart at page 1. The walk re-ledgers the next live cursor itself.
    let canonicalOrigin = "";
    let resumeCursor: string | null = null;
    try {
      const parsed = new URL(cleanUrl);
      canonicalOrigin = parsed.origin;
      resumeCursor = parsed.searchParams.get("cursor");
    } catch {
      canonicalOrigin = "";
    }
    if (!canonicalOrigin) {
      return { pageUrl: cleanUrl, finalUrl: cleanUrl, articles: [], discoveredNextUrls: [], method: "failed" };
    }
    const walk = await discoverSubstackArchiveApiArticles(
      canonicalOrigin,
      normalizeRegistryDomain(canonicalOrigin),
      null,
      { isPersonalSite: context.isPersonalSite, authorName: context.authorName, resumeCursor, ...(typeof context.deadlineMs === "number" ? { deadlineMs: context.deadlineMs } : {}) },
      null
    );
    // No-forward-progress is transient failure, never terminal drain: zero pages succeeded
    // without terminal proof means the resume cursor endpoint sustained a failure — the
    // original token must be preserved, not consumed.
    const telemetry = (walk as { walkTelemetry?: { pages_succeeded?: number; terminal?: boolean; stop_reason?: string } }).walkTelemetry;
    const zeroProgress = !!telemetry && telemetry.pages_succeeded === 0 && telemetry.terminal !== true;
    if (zeroProgress) {
      return {
        pageUrl: cleanUrl,
        finalUrl: cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
      };
    }
    return {
      pageUrl: cleanUrl,
      finalUrl: cleanUrl,
      articles: walk.articles,
      discoveredNextUrls: walk.incompleteArchiveUrls,
      method: "substack_archive_api",
    };
  }

  if (/\/ghost\/api\/content\/posts\/?(?:\?|$)/.test(cleanUrl)) {
    const ghostStatus: { status?: number } = {};
    const result = await fetchJsonWithTimeout(cleanUrl, GHOST_ARCHIVE_PAGE_TIMEOUT_MS, ghostStatus);
    const json = result?.json as { posts?: unknown; meta?: { pagination?: { pages?: unknown } } } | null;
    if (!result || !json || !Array.isArray(json.posts)) {
      return {
        pageUrl: cleanUrl,
        finalUrl: result?.finalUrl || cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
        failureStatus: ghostStatus.status,
      };
    }
    let canonicalOrigin = "";
    let pageNumber = 1;
    let apiKey = "";
    try {
      const parsedApiUrl = new URL(result.finalUrl || cleanUrl);
      canonicalOrigin = parsedApiUrl.origin;
      pageNumber = Math.max(1, Number(parsedApiUrl.searchParams.get("page") || "1") || 1);
      apiKey = parsedApiUrl.searchParams.get("key") || "";
    } catch {
      return {
        pageUrl: cleanUrl,
        finalUrl: result.finalUrl || cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
      };
    }
    const posts = (json.posts as GhostApiPost[]).map((post) => ({ ...post, evidencePageUrl: result.finalUrl || cleanUrl }));
    const articles = ghostApiPostsToArticles(
      posts,
      canonicalOrigin,
      context.domain,
      context.authorName,
      { isPersonalSite: context.isPersonalSite, authorName: context.authorName }
    );
    const totalPages = Number(json.meta?.pagination?.pages || pageNumber);
    const discoveredNextUrls: string[] = [];
    if (apiKey && posts.length > 0 && Number.isFinite(totalPages) && pageNumber < totalPages) {
      const nextUrl = ghostApiPostsEndpoint(canonicalOrigin, apiKey, pageNumber + 1);
      if (nextUrl) discoveredNextUrls.push(nextUrl);
    }
    return {
      pageUrl: cleanUrl,
      finalUrl: result.finalUrl || cleanUrl,
      articles,
      discoveredNextUrls,
      method: "ghost_api",
    };
  }

  if (/\/wp-json\/wp\/v2\/posts(?:\?|$)/.test(cleanUrl)) {
    const wpStatus: { status?: number } = {};
    const result = await fetchJsonWithTimeout(cleanUrl, WORDPRESS_ARCHIVE_PAGE_TIMEOUT_MS, wpStatus);
    if (!result || !Array.isArray(result.json)) {
      return {
        pageUrl: cleanUrl,
        finalUrl: cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
        failureStatus: wpStatus.status,
      };
    }
    let canonicalOrigin = "";
    let pageNumber = 1;
    try {
      const parsedApiUrl = new URL(result.finalUrl || cleanUrl);
      canonicalOrigin = parsedApiUrl.origin;
      pageNumber = Math.max(1, Number(parsedApiUrl.searchParams.get("page") || "1") || 1);
    } catch {
      return {
        pageUrl: cleanUrl,
        finalUrl: result.finalUrl || cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
      };
    }
    const posts = (result.json as WordPressApiPost[]).map((post) => ({ ...post, evidencePageUrl: result.finalUrl || cleanUrl }));
    const authorIds = Array.from(new Set(
      posts
        .map((post) => Number(post.author))
        .filter((id) => Number.isInteger(id) && id > 0)
    ));
    const usersById = await fetchWordPressApiAuthorMap(canonicalOrigin, authorIds);
    const articles = wordPressApiPostsToArticles(
      posts,
      usersById,
      canonicalOrigin,
      context.domain,
      context.authorName,
      { isPersonalSite: context.isPersonalSite, authorName: context.authorName },
      result.finalUrl || cleanUrl
    );
    const totalPagesHeader = Number(result.headers.get("x-wp-totalpages") || String(pageNumber));
    const discoveredNextUrls: string[] = [];
    if (posts.length > 0 && Number.isFinite(totalPagesHeader) && pageNumber < totalPagesHeader) {
      const nextUrl = wordPressPostsEndpoint(canonicalOrigin, pageNumber + 1);
      if (nextUrl) discoveredNextUrls.push(nextUrl);
    }
    return {
      pageUrl: cleanUrl,
      finalUrl: result.finalUrl || cleanUrl,
      articles,
      discoveredNextUrls,
      method: "wordpress_api",
    };
  }

  const tryFirecrawlFallback = async (
    fallbackFinalUrl: string
  ): Promise<IncrementalArchiveFetchResult | null> => {
    if (!isFirecrawlConfigured(env)) return null;
    const fcPage = await fetchNextAuthorArchivePagesViaFirecrawl(env, [cleanUrl], {
      authorName: context.authorName,
      domain: context.domain,
      isPersonalSite: context.isPersonalSite,
      maxPages: 1,
    });
    if (!fcPage.ok || fcPage.articles.length === 0) return null;
    return {
      pageUrl: cleanUrl,
      finalUrl: fallbackFinalUrl,
      articles: fcPage.articles.map((a) =>
        normalizeRegistryArticle({
          title: a.title,
          url: a.url,
          published_at: a.published_at,
          summary: a.summary,
          cover_image_url: a.cover_image_url,
          source_domain: a.source_domain || extractArticleOwnDomain(a.url, context.domain),
          source_name: a.source_name || extractArticleOwnDomain(a.url, context.domain) || context.domain,
          content_kind: a.content_kind,
          audio_url: a.audio_url ?? null,
        })
      ),
      discoveredNextUrls: fcPage.nextArchiveUrls,
      method: "firecrawl",
    };
  };

  const pageDomain = extractArticleOwnDomain(cleanUrl, context.domain) || context.domain;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), PAGE_FETCH_TIMEOUT_MS);
  try {
    const resp = await fetch(cleanUrl, {
      method: "GET",
      redirect: "follow",
      signal: controller.signal,
      headers: {
        "User-Agent": USER_AGENT,
        Accept:
          "application/rss+xml, application/atom+xml, application/feed+json, text/html, application/xhtml+xml;q=0.9, */*;q=0.1",
      },
    });
    if (!resp.ok) {
      await resp.body?.cancel().catch(() => {});
      const fcFallback = await tryFirecrawlFallback(resp.url || cleanUrl);
      if (fcFallback) return fcFallback;
      return {
        pageUrl: cleanUrl,
        finalUrl: resp.url || cleanUrl,
        articles: [],
        discoveredNextUrls: [],
        method: "failed",
      };
    }

    const finalUrl = resp.url || cleanUrl;
    const contentType = (resp.headers.get("content-type") || "").toLowerCase();
    const rawText = (await resp.text()).slice(0, MAX_AUTHOR_ARCHIVE_HTML_CHARS);
    const trimmed = rawText.trimStart();

    const looksLikeFeed =
      contentType.includes("rss") ||
      contentType.includes("atom") ||
      contentType.includes("xml") ||
      contentType.includes("feed+json") ||
      trimmed.startsWith("<?xml") ||
      /^<(?:rss|feed)\b/i.test(trimmed) ||
      (trimmed.startsWith("{") && trimmed.includes("jsonfeed.org"));

    if (looksLikeFeed) {
      const parsed = parseFeedDocument(rawText, finalUrl, contentType, MAX_PERSISTED_AUTHOR_ARTICLES, {
        authorName: context.authorName,
        isPersonalSite: context.isPersonalSite,
      });
      if (parsed) {
        const allowAllAuthors =
          context.isPersonalSite || isAuthorScopedFeedUrl(finalUrl, context.authorName);
        const filteredFeedItems = parsed.articles.filter((item) => {
          if (allowAllAuthors) return true;
          if (!item.author_name || !context.authorName) return false;
          return !namesConflict(context.authorName, item.author_name);
        });
        const articles = filteredFeedItems.map((a) =>
          normalizeRegistryArticle({
            title: a.title,
            url: a.url,
            published_at: a.published_at,
            summary: a.summary,
            cover_image_url: a.cover_image_url,
            source_domain: extractArticleOwnDomain(a.url, pageDomain),
            source_name: a.source_name || pageDomain,
            content_kind: a.content_kind,
            audio_url: a.audio_url ?? null,
          })
        );
        const discoveredNextUrls = extractNextFeedUrlsFromFeedDocument(rawText, finalUrl);
        return {
          pageUrl: cleanUrl,
          finalUrl,
          articles,
          discoveredNextUrls,
          method: "feed",
        };
      }
    }

    const cleanOptions = {
      authorName: context.authorName,
      isPersonalSite: context.isPersonalSite,
    };
    const rawHtmlArticles = extractArticlesFromHtml(
      rawText,
      finalUrl,
      pageDomain,
      context.isPersonalSite ? context.authorName : pageDomain,
      { isPersonalSite: context.isPersonalSite, authorName: context.authorName }
    );
    // Attribution invariant (multi-author publisher surfaces): isCleanAuthorWorkItem is
    // hygiene only — it validates work shape but NEVER proves authorship. On non-personal
    // sites a shallow HTML row is admissible only when the card itself carries exact author
    // evidence (author_name / byline_authors exact match); sitewide/recommendation links on
    // author archive pages otherwise enter as wrong-author works (real Vox regression).
    const exactTarget = context.isPersonalSite ? null : normalizedExactPersonName(context.authorName);
    // Structure-aware attribution (author-archive main column): when the page URL itself is
    // the author's archive (/authors/<slug>, /profile/<slug>, … matching their name), the
    // main content stream is their bibliography by construction — per-card bylines are
    // legitimately omitted there. Rail/recommendation surface is excluded upstream by card
    // hygiene; what remains is authored-by-construction. Off-archive surfaces still require
    // exact card evidence.
    const pageIsOwnAuthorArchive = (() => {
      if (!exactTarget) return false;
      try {
        const path = new URL(finalUrl).pathname.toLowerCase();
        const m = /\/(?:authors?|contributors?|writers?|people|profiles?|by|staff|team|columnists?)\/([a-z0-9-]+)/.exec(path);
        if (!m) return false;
        const slugName = m[1].replace(/-/g, " ").replace(/\s+/g, "");
        return slugName === exactTarget.replace(/\s+/g, "");
      } catch {
        return false;
      }
    })();
    const cleanHtmlArticles = rawHtmlArticles
      .filter((art) => isCleanAuthorWorkItem(art, cleanOptions))
      .filter((art) => {
        if (!exactTarget) return true;
        if (pageIsOwnAuthorArchive) return true;
        if (normalizedExactPersonName(art.author_name) === exactTarget) return true;
        const bylines = Array.isArray(art.byline_authors) ? art.byline_authors : [];
        return bylines.some((name) => normalizedExactPersonName(name) === exactTarget);
      })
      .map(normalizeRegistryArticle);
    const discoveredNextUrls = extractPaginationLinksFromHtml(rawText, finalUrl, pageDomain);
    if (
      cleanHtmlArticles.length === 0 ||
      (!context.isPersonalSite && cleanHtmlArticles.length < 3)
    ) {
      const fcFallback = await tryFirecrawlFallback(finalUrl);
      if (fcFallback) {
        return {
          ...fcFallback,
          discoveredNextUrls:
            fcFallback.discoveredNextUrls.length > 0
              ? fcFallback.discoveredNextUrls
              : discoveredNextUrls,
        };
      }
    }
    return {
      pageUrl: cleanUrl,
      finalUrl,
      articles: cleanHtmlArticles,
      discoveredNextUrls,
      method: "html",
    };
  } catch {
    const fcFallback = await tryFirecrawlFallback(cleanUrl);
    if (fcFallback) return fcFallback;
    return {
      pageUrl: cleanUrl,
      finalUrl: cleanUrl,
      articles: [],
      discoveredNextUrls: [],
      method: "failed",
    };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * `GET /v1/authors/:authorId/articles?cursor=20&limit=20&kind=all`
 * Cursor-based incremental pagination backed by R2 AuthorRegistryRecord with strict
 * zero-re-fetch guarantee (`fetched_page_urls` deduplication ledger).
 */
export async function handleAuthorArticlesPage(
  request: Request,
  rawAuthorId: string,
  ctx?: ExecutionContext,
  env?: AuthorResolveEnv,
  options?: { pageFetcher?: IncrementalArchivePageFetcher }
): Promise<Response> {
  if (request.method !== "GET") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use GET /v1/authors/:authorId/articles" },
      { status: 405, headers: { Allow: "GET" } }
    );
  }

  const authorId = decodeURIComponent(rawAuthorId || "").trim().toLowerCase();
  if (!authorId || !/^[a-z0-9-]{8,64}$/.test(authorId)) {
    return Response.json(
      { code: "INVALID_AUTHOR_ID", message: "A valid author_id path parameter is required." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const reqUrl = new URL(request.url);
  const rawCursor = (reqUrl.searchParams.get("cursor") || "0").trim() || "0";
  const continuationCursorMatch = /^v2:(\d+):(\d+)$/.exec(rawCursor);
  if (!/^\d+$/.test(rawCursor) && !continuationCursorMatch) {
    return Response.json(
      { code: "INVALID_CURSOR", message: "cursor must be a non-negative integer offset." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }
  const offset = Number.parseInt(continuationCursorMatch ? continuationCursorMatch[1] : rawCursor, 10);
  const cursorCatalogWatermark = continuationCursorMatch ? Number.parseInt(continuationCursorMatch[2], 10) : null;

  const rawLimit = reqUrl.searchParams.get("limit");
  let limit = DEFAULT_AUTHOR_PAGE_SIZE;
  if (rawLimit !== null && rawLimit.trim() !== "") {
    if (!/^\d+$/.test(rawLimit.trim())) {
      return Response.json(
        { code: "INVALID_LIMIT", message: "limit must be an integer between 1 and 50." },
        { status: 400, headers: { "Cache-Control": "no-store" } }
      );
    }
    limit = Math.max(1, Math.min(MAX_AUTHOR_PAGE_SIZE, Number.parseInt(rawLimit.trim(), 10)));
  }

  const kind = parseAuthorContentKindFilter(reqUrl.searchParams.get("kind"));
  if (!kind) {
    return Response.json(
      {
        code: "INVALID_CONTENT_KIND",
        message: "kind must be one of all, article, book, podcast, newsletter, x_article, video, discussion, qanda.",
      },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const lookup = await lookupAuthorRegistry(env, { authorId });
  if (!lookup.hit || !lookup.record) {
    return Response.json(
      { code: "AUTHOR_NOT_FOUND", message: `Author ${authorId} not found in registry.` },
      { status: 404, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (lookup.didAutoHeal && env?.CONTENT_BUCKET) {
    await saveAuthorRegistryRecord(env, lookup.record, { ctx });
  }

  const record = lookup.record;
  const existingArticles = (Array.isArray(record.articles) ? record.articles : []).map(
    normalizeRegistryArticle
  );
  const initialLedgers = mergePaginationLedgers({
    existingFetched: record.fetched_page_urls,
    existingNext: record.next_archive_urls,
  });

  const filterByKind = (items: ReadonlyArray<ResolvedAuthorArticle>): ResolvedAuthorArticle[] =>
    kind === "all"
      ? [...items]
      : items.filter(
          (item) =>
            normalizeAuthorContentKind(item.content_kind, {
              url: item.url,
              title: item.title,
              audioUrl: item.audio_url,
            }) === kind
        );

  const cachedFiltered = filterByKind(existingArticles);
  const continuationCursorExhausted =
    cursorCatalogWatermark !== null &&
    existingArticles.length <= cursorCatalogWatermark &&
    !record.bibliography_continuation_incomplete_at;

  // 1. Fast R2 Cache Hit Path (<100ms, ZERO external requests!)
  const needsMoreFromArchives =
    cachedFiltered.length < offset + limit &&
    initialLedgers.nextArchiveUrls.length > 0 &&
    kind !== "podcast" &&
    existingArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES;
  const continuationKindAllowed = kind !== "podcast" && kind !== "video";
  const recordXHandle = registryRecordXHandle(record);
  const continuationChannelAvailable = registryContinuationChannelAvailable(record, env);
  const canRunContinuationDiscovery = (catalogCount: number): boolean =>
    canRunRegistryContinuationDiscovery(record, catalogCount);
  let shouldRunContinuationDiscovery =
    cachedFiltered.length <= offset &&
    cachedFiltered.length < offset + limit &&
    initialLedgers.nextArchiveUrls.length === 0 &&
    continuationKindAllowed &&
    continuationChannelAvailable &&
    record.bibliography_exhausted !== true &&
    existingArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES &&
    !continuationCursorExhausted &&
    canRunContinuationDiscovery(existingArticles.length);

  if (!needsMoreFromArchives && !shouldRunContinuationDiscovery) {
    const slice = cachedFiltered.slice(offset, offset + limit);
    const hasMoreInCache = cachedFiltered.length > offset + slice.length;
    const hasUnseenArchives =
      kind !== "podcast" &&
      initialLedgers.nextArchiveUrls.length > 0 &&
      existingArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES;
    // If this page exactly consumes the cached frontier, keep one lightweight probe alive.
    // The client prefetches before the last rows, so this cursor is the signal that the next
    // request must perform archive/cross-web continuation rather than silently stopping at 20/40/60.
    const continuationRetryAfterSeconds = continuationIncompleteRetryAfterSeconds(record);
    const continuationRetryable =
      continuationRetryAfterSeconds !== null && record.bibliography_exhausted !== true;
    const shouldProbePastExactCacheFrontier =
      cachedFiltered.length === offset + slice.length &&
      continuationKindAllowed &&
      continuationChannelAvailable &&
      record.bibliography_exhausted !== true &&
      existingArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES &&
      !continuationCursorExhausted &&
      (continuationRetryable || canRunContinuationDiscovery(existingArticles.length));
    const hasMore = hasMoreInCache || hasUnseenArchives || shouldProbePastExactCacheFrontier;
    const retryCursor = `v2:${offset}:${cursorCatalogWatermark ?? existingArticles.length}`;
    const nextCursor = hasMore
      ? continuationRetryable && slice.length === 0 && !hasMoreInCache && !hasUnseenArchives
        ? retryCursor
        : String(offset + slice.length)
      : null;
    const { contentKinds, sourceDomains } = computeAuthorArticleFacets(existingArticles);

    const payload: AuthorArticlesPagePayload = {
      author_id: record.author_id,
      articles: slice,
      article_count: record.article_count,
      returned_count: slice.length,
      cursor: String(offset),
      next_cursor: nextCursor,
      has_more: hasMore,
      works_snapshot_hash: record.works_snapshot_hash ?? null,
      works_reconcile_revision: record.works_reconcile_revision ?? 0,
      fetched_new_count: 0,
      served_from_cache: true,
      content_kinds: contentKinds,
      source_domains: sourceDomains,
      ...(continuationRetryable
        ? { continuation_incomplete: true, retry_after_seconds: continuationRetryAfterSeconds }
        : {}),
    };
    // A continuation-incomplete response must make progress: schedule real revalidation
    // so the client's retry actually re-enters the enrich pipeline (dedup TTL throttles cost).
    if (continuationRetryable && env?.CONTENT_BUCKET) {
      try {
        const enqueuePromise = enqueueAuthorEnrichJob(
          env,
          {
            authorId: record.author_id,
            domain: record.domain,
            authorName: record.display_name,
            handle: recordXHandle,
            trigger: "incomplete_revalidate",
          } as never
        );
        if (ctx && typeof ctx.waitUntil === "function") {
          ctx.waitUntil(enqueuePromise);
        } else {
          await enqueuePromise;
        }
      } catch {
        // scheduling failure is non-fatal; incomplete state is still explicit in the payload
      }
    }
    return new Response(JSON.stringify(payload), {
      status: 200,
      headers: {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "public, max-age=300",
        "X-ReaderPod-Author-Cache": "HIT",
      },
    });
  }

  // 2. Incremental Unseen-Page Fetch Path (Zero-Re-Fetch Guarantee via fetched_page_urls ledger!)
  const fetchedSet = new Set(initialLedgers.fetchedPageUrls);
  const unseenBatch: string[] = [];
  const remainingQueue: string[] = [];
  for (const candidate of initialLedgers.nextArchiveUrls) {
    if (fetchedSet.has(candidate)) continue;
    // Structured continuation tokens are not fetchable HTML/feed pages: they belong to
    // adapter-specific resumers, never the bottom-scroll fetch queue. They stay in the
    // remaining ledger untouched so a failed "fetch" can never silently delete them and
    // the drain check keeps blocking false completed until the resumer consumes them.
    if (/^x-articles:\/\/id:\d+\/articles\?cursor=.+$/i.test(candidate)) {
      // x-articles tokens are consumed INLINE below by the numeric adapter resumer:
      // bottom-scroll either yields rows/replacement cursor/terminal proof or an
      // explicit incomplete signal — never a silent same-cursor empty page.
      continue;
    }
    if (/^(?:deepwalk|x-articles|ledger-overflow):\/\//i.test(candidate)) {
      remainingQueue.push(candidate);
      continue;
    }
    if (unseenBatch.length < MAX_INCREMENTAL_ARCHIVE_PAGES_PER_CALL) {
      unseenBatch.push(candidate);
    } else {
      remainingQueue.push(candidate);
    }
  }

  // Inline x-articles continuation consumption (bounded): the token's tail walk resumes
  // at its exact cursor. Terminal proof drains the token; an advanced cursor writes exactly
  // one replacement; transient failure without advancement keeps the old token and marks
  // the continuation explicitly incomplete so the response never loops an empty numeric cursor.
  const xInlineTokens: Array<{ token: string; uid: string; cursor: string }> = [];
  for (const candidate of initialLedgers.nextArchiveUrls) {
    if (typeof candidate !== "string") continue;
    const m = /^x-articles:\/\/id:(\d+)\/articles\?cursor=(.+)$/i.exec(candidate);
    if (m) xInlineTokens.push({ token: candidate, uid: m[1], cursor: decodeURIComponent(m[2]) });
  }
  const newlyFetchedUrls: string[] = [];
  const newlyDiscoveredNextUrls: string[] = [];
  const incomingArchiveArticles: ResolvedAuthorArticle[] = [];
  let xInlineIncomplete = false;
  let xInlinePositiveClosure = false;
  if (xInlineTokens.length > 0) {
    try {
      const { resolveXNumericUserIdFromProfile, walkXArticles } = await import("./author-x-articles");
      const priorIds = new Set<string>();
      for (const row of existingArticles) {
        const entityId = (row as { x_article_id?: string }).x_article_id;
        if ((row as { x_article_verified?: boolean }).x_article_verified === true && typeof entityId === "string" && entityId) {
          priorIds.add(entityId);
        }
      }
      let inlineOfficialTotal: number | null = null;
      if (recordXHandle) {
        try {
          const ssr = await resolveXNumericUserIdFromProfile(recordXHandle);
          inlineOfficialTotal = ssr?.seedTweetCount ?? null;
        } catch {
          inlineOfficialTotal = null;
        }
      }
      for (const t of xInlineTokens) {
        try {
          const walk = await walkXArticles({
            numericUserId: t.uid,
            authorDisplayName: record.display_name,
            officialArticleTotal: inlineOfficialTotal,
            startCursor: t.cursor,
            priorCountedIds: priorIds,
            maxPages: 4,
          });
          let inlineHydrationDropped = 0;
          for (const work of walk.works) {
            const workTime = work.published_at ? Date.parse(work.published_at) : 0;
            if (!Number.isFinite(workTime) || workTime < 315532800000) {
              inlineHydrationDropped += 1;
              continue;
            }
            incomingArchiveArticles.push({
              title: work.title,
              url: work.url,
              published_at: work.published_at,
              byline_authors: [record.display_name],
              content_kind: "x_article",
              source_domain: "x.com",
              evidence_source_url: recordXHandle ? `https://x.com/${recordXHandle}` : null,
              summary: null,
              source_name: "X",
              cover_image_url: null,
              audio_url: null,
              ...(work.x_article_id ? { x_article_id: work.x_article_id, x_article_verified: true } : {}),
              ...(work.x_source_post_id ? { x_source_post_id: work.x_source_post_id } : {}),
            } as ResolvedAuthorArticle);
            if (work.x_article_id) priorIds.add(work.x_article_id);
          }
          if (walk.exhausted || (!walk.failure && !walk.lastCursor)) {
            // Terminal proof: drain — nothing remains beyond this checkpoint.
            // Positive exhaustion (union count reached official total) is record-level
            // closure state: the bottom-scroll must terminate instead of forcing an
            // extra cross-web probe for a source already proven complete.
            if (walk.exhausted && inlineOfficialTotal !== null && inlineHydrationDropped === 0) xInlinePositiveClosure = true;
            continue;
          }
          if (!walk.exhausted && walk.lastCursor && walk.lastCursor !== t.cursor) {
            newlyDiscoveredNextUrls.push(`x-articles://id:${t.uid}/articles?cursor=${encodeURIComponent(walk.lastCursor)}`);
            continue;
          }
          // Transient failure without cursor advancement: keep the old token, flag incomplete.
          remainingQueue.push(t.token);
          xInlineIncomplete = true;
        } catch {
          remainingQueue.push(t.token);
          xInlineIncomplete = true;
        }
      }
    } catch {
      for (const t of xInlineTokens) remainingQueue.push(t.token);
      xInlineIncomplete = true;
    }
  }

  // deepwalk/ledger-overflow tokens cannot be consumed inline (they need the full enrich
  // pipeline's adapter machinery) — but they MUST make progress: schedule a real author
  // revalidation, which resumes them through enrichAuthorAndPersist's deepwalk checkpoints.
  // The dedup TTL inside the enrich queue prevents bottom-scroll pagination from
  // re-burning the same job on every request.
  const deepwalkTokensOpen = initialLedgers.nextArchiveUrls.some((entry) =>
    typeof entry === "string" && /^(?:deepwalk|ledger-overflow):\/\//i.test(entry)
  );
  if (deepwalkTokensOpen && env?.CONTENT_BUCKET) {
    try {
      const enqueuePromise = enqueueAuthorEnrichJob(
        env,
        {
          authorId: record.author_id,
          domain: record.domain,
          authorName: record.display_name,
          handle: recordXHandle,
          trigger: "incomplete_revalidate",
        } as never
      );
      if (ctx && typeof ctx.waitUntil === "function") {
        ctx.waitUntil(enqueuePromise);
      } else {
        await enqueuePromise;
      }
    } catch {
      // scheduling failure is non-fatal: the v2 retry cursor still surfaces incomplete state
    }
  }

  const pageFetcher = options?.pageFetcher ?? fetchIncrementalArchivePage;
  const fetchResults = await Promise.all(
    unseenBatch.map((pageUrl) =>
      pageFetcher(
        pageUrl,
        {
          authorId: record.author_id,
          authorName: record.display_name,
          domain: record.domain,
          isPersonalSite: record.is_personal_site,
        },
        env
      )
    )
  );

  const pageCleanOptions = {
    authorName: record.display_name,
    isPersonalSite: record.is_personal_site,
  };
  for (const res of fetchResults) {
    if (res.method !== "failed") {
      newlyFetchedUrls.push(res.pageUrl);
      if (res.finalUrl && res.finalUrl !== res.pageUrl) {
        newlyFetchedUrls.push(res.finalUrl);
      }
    } else if (isDefinitiveArchiveProbeNegative(res.failureStatus)) {
      // 404/410 are definitive negatives: the archive page provably does not exist, so
      // retrying it in later continuation waves is pure cost. Ledger it as fetched —
      // terminal, never re-fetched.
      newlyFetchedUrls.push(res.pageUrl);
    } else if (/^https?:\/\//i.test(res.pageUrl)) {
      // 429/5xx/timeout/unknown transient failures must NEVER enter the fetched ledger;
      // they stay in the next-page ledger so retry waves re-request them.
      newlyDiscoveredNextUrls.push(res.pageUrl);
    }
    newlyDiscoveredNextUrls.push(...res.discoveredNextUrls);
    for (const art of res.articles) {
      if (isCleanAuthorWorkItem(art, pageCleanOptions)) {
        incomingArchiveArticles.push(art);
      }
    }
  }

  // Merge archive-page results first. If the final archive batch is empty or contains only
  // duplicates, immediately fall through to cross-web continuation in the same bottom-scroll
  // request instead of returning an empty terminal page that the client cannot advance past.
  const archiveMerge = await deduplicateAndMergeArticles(
    existingArticles,
    incomingArchiveArticles,
    MAX_PERSISTED_AUTHOR_ARTICLES
  );
  let updatedLedgers = mergePaginationLedgers({
    existingFetched: initialLedgers.fetchedPageUrls,
    incomingFetched: newlyFetchedUrls,
    existingNext: remainingQueue,
    incomingNext: newlyDiscoveredNextUrls,
  });
  if (
    !shouldRunContinuationDiscovery &&
    needsMoreFromArchives &&
    archiveMerge.addedCount === 0 &&
    updatedLedgers.nextArchiveUrls.length === 0 &&
    continuationKindAllowed &&
    continuationChannelAvailable &&
    record.bibliography_exhausted !== true &&
    archiveMerge.merged.length < MAX_PERSISTED_AUTHOR_ARTICLES &&
    !continuationCursorExhausted &&
    canRunContinuationDiscovery(archiveMerge.merged.length)
  ) {
    shouldRunContinuationDiscovery = true;
  }

  if (shouldRunContinuationDiscovery && env?.CONTENT_BUCKET) {
    // Mark the paid attempt before starting it. This is deliberately conservative: concurrent
    // bottom-scroll requests must not each launch the same cross-web search while the first one
    // is still in flight, and a crashed attempt must not immediately re-burn paid discovery.
    try {
      await saveAuthorRegistryRecord(
        { CONTENT_BUCKET: env.CONTENT_BUCKET },
        {
          ...record,
          articles: archiveMerge.merged,
          article_count: archiveMerge.merged.length,
          fetched_page_urls: updatedLedgers.fetchedPageUrls,
          next_archive_urls: updatedLedgers.nextArchiveUrls,
          bibliography_continuation_article_count: archiveMerge.merged.length,
          bibliography_continuation_attempted_at: new Date().toISOString(),
        }
      );
    } catch {
      shouldRunContinuationDiscovery = false;
    }
  }

  let continuationDeepSearchSucceeded = false;
  let continuationEvidenceIncomplete = false;
  let continuationXEnumerationComplete: boolean | null = null;
  const continuationIncomingArticles: ResolvedAuthorArticle[] = [];
  if (shouldRunContinuationDiscovery) {
    const textualCountBeforeContinuation = countEditorialBibliographyWorks(archiveMerge.merged);
    const firecrawlContinuationPromise = isFirecrawlConfigured(env)
      ? enrichAuthorViaFirecrawl(
          {
            authorName: record.display_name,
            domain: record.domain,
            isPersonalSite: record.is_personal_site,
            profileUrl: record.profile_url,
            handle: recordXHandle,
            bio: record.bio,
            existingAvatarUrl: record.avatar_source_url,
            existingArticlesCount: textualCountBeforeContinuation,
            existingArticleUrls: archiveMerge.merged.map((article) => article.url),
            fetchedPageUrls: [...initialLedgers.fetchedPageUrls, ...newlyFetchedUrls],
            forceTrigger: true,
            forceCrossWebSearch: true,
            maxArticles: textualCountBeforeContinuation + 12,
          },
          env
        )
      : Promise.resolve(null);
    const googleContinuationDecodeBudget = createGoogleNewsDecodeBudget(8);
    const googleContinuationPromise = isGoogleNewsRecallEnabled(env)
      ? Promise.all([
          fetchGoogleNewsRssArticlesDetailed(record.display_name, null, undefined, "articles", 12, env, googleContinuationDecodeBudget),
          ...(isXHost(record.domain)
            ? []
            : [fetchGoogleNewsRssArticlesDetailed(record.display_name, record.domain, undefined, null, 8, env, googleContinuationDecodeBudget)]),
        ])
      : Promise.resolve([]);
    const [continuation, xContinuation, googleContinuationResults] = await Promise.all([
      firecrawlContinuationPromise,
      recordXHandle ? fetchPublicXAuthorArticles(recordXHandle, record.display_name) : Promise.resolve(null),
      googleContinuationPromise,
    ]);
    continuationDeepSearchSucceeded = isFirecrawlConfigured(env)
      ? Boolean(continuation && didFirecrawlDeepSearchSucceed(continuation))
      : false;
    continuationEvidenceIncomplete = isFirecrawlConfigured(env) && !continuationDeepSearchSucceeded;
    const googleContinuationCandidates = googleContinuationResults.flatMap((result) => result.articles);
    const googleContinuationDecodeIncomplete =
      googleContinuationResults.some((result) => result.incomplete) ||
      googleContinuationCandidates.some(
        (candidate) =>
          candidate.google_news_decode_failed === true &&
          candidate.google_news_decode_reason !== "google_news_decode_not_requested"
      );
    if (googleContinuationDecodeIncomplete) {
      continuationDeepSearchSucceeded = false;
      continuationEvidenceIncomplete = true;
    }
    if (recordXHandle) {
      continuationXEnumerationComplete =
        record.x_articles_enumeration_complete === true || xContinuation?.enumerationComplete === true;
      if (!continuationXEnumerationComplete) {
        continuationDeepSearchSucceeded = false;
        continuationEvidenceIncomplete = true;
      }
      for (const article of xContinuation?.articles || []) {
        if (isCleanAuthorWorkItem(article, pageCleanOptions)) continuationIncomingArticles.push(article);
      }
    }
    newlyFetchedUrls.push(...(continuation?.fetchedPageUrls || []));
    newlyDiscoveredNextUrls.push(...(continuation?.nextArchiveUrls || []));
    const verifiedContinuationArticles = await verifyMixedXWorkItems(continuation?.articles || [], recordXHandle);
    for (const art of verifiedContinuationArticles) {
      if (!isUnverifiedXWork(art) && isCleanAuthorWorkItem(art, pageCleanOptions)) {
        continuationIncomingArticles.push(art);
      }
    }

    const continuationKeys = new Set<string>();
    for (const article of [...archiveMerge.merged, ...continuationIncomingArticles]) {
      for (const url of [article.url, article.evidence_url, article.evidence_source_url]) {
        if (typeof url === "string" && url.trim()) continuationKeys.add(canonicalArticleMatchKey(url));
      }
    }
    const uniqueGoogleCandidates: ResolvedAuthorArticle[] = [];
    const seenGoogleKeys = new Set<string>();
    for (const candidate of googleContinuationCandidates) {
      if (isGoogleNewsArticleUrl(candidate.url)) continue;
      if (isExactGoogleNewsAuthorArchiveCandidate(candidate.title, candidate.url, record.display_name)) continue;
      const key = canonicalArticleMatchKey(candidate.url);
      if (!key || continuationKeys.has(key) || seenGoogleKeys.has(key)) continue;
      seenGoogleKeys.add(key);
      uniqueGoogleCandidates.push(candidate);
      if (uniqueGoogleCandidates.length >= 16) break;
    }
    const exactArchiveGoogleContinuationCandidates = googleContinuationCandidates.filter((candidate) =>
      isExactGoogleNewsAuthorArchiveCandidate(candidate.title, candidate.url, record.display_name)
    );
    if (exactArchiveGoogleContinuationCandidates.length > 0) {
      await markGoogleNewsCandidateVerificationOutcome(
        record.display_name,
        exactArchiveGoogleContinuationCandidates,
        { accepted: [], unevaluated: [] },
        env
      );
    }
    const alreadyKnownGoogleCandidates = googleContinuationCandidates.filter((candidate) => {
      if (isGoogleNewsArticleUrl(candidate.url)) return false;
      const key = canonicalArticleMatchKey(candidate.url);
      return Boolean(key && continuationKeys.has(key));
    });
    if (alreadyKnownGoogleCandidates.length > 0) {
      await markGoogleNewsCandidateVerificationOutcome(
        record.display_name,
        alreadyKnownGoogleCandidates,
        { accepted: alreadyKnownGoogleCandidates, unevaluated: [] },
        env
      );
    }
    const verifiedGoogleContinuation = await verifyGoogleNewsRecallCandidates(
      env,
      uniqueGoogleCandidates,
      {
        authorName: record.display_name,
        primaryDomain: record.domain,
        bio: record.bio,
        knownTitles: archiveMerge.merged.slice(0, 5).map((article) => article.title),
      }
    );
    await markGoogleNewsCandidateVerificationOutcome(record.display_name, uniqueGoogleCandidates, verifiedGoogleContinuation, env);
    if (verifiedGoogleContinuation.incomplete) {
      continuationDeepSearchSucceeded = false;
      continuationEvidenceIncomplete = true;
    }
    for (const article of verifiedGoogleContinuation.accepted) {
      if (isCleanAuthorWorkItem(article, pageCleanOptions)) continuationIncomingArticles.push(article);
    }
  }

  updatedLedgers = mergePaginationLedgers({
    existingFetched: initialLedgers.fetchedPageUrls,
    incomingFetched: newlyFetchedUrls,
    existingNext: remainingQueue,
    incomingNext: newlyDiscoveredNextUrls,
  });
  const continuationMerge = await deduplicateAndMergeArticles(
    archiveMerge.merged,
    continuationIncomingArticles,
    MAX_PERSISTED_AUTHOR_ARTICLES
  );
  const mergedArticles = continuationMerge.merged;
  const continuationAddedCount = continuationMerge.addedCount;
  const addedCount = archiveMerge.addedCount + continuationAddedCount;

  const nowIso = new Date().toISOString();
  const updatedRecord: AuthorRegistryRecord = {
    ...record,
    articles: mergedArticles,
    article_count: mergedArticles.length,
    fetched_page_urls: updatedLedgers.fetchedPageUrls,
    next_archive_urls: updatedLedgers.nextArchiveUrls,
    bibliography_discovery_version:
      shouldRunContinuationDiscovery && continuationDeepSearchSucceeded
        ? AUTHOR_BIBLIOGRAPHY_DISCOVERY_VERSION
        : (record.bibliography_discovery_version ?? 0),
    ...(shouldRunContinuationDiscovery
      ? {
          bibliography_continuation_article_count: archiveMerge.merged.length,
          ...(continuationEvidenceIncomplete
            ? {
                bibliography_continuation_incomplete_at: nowIso,
                bibliography_continuation_attempted_at: undefined,
              }
            : {
                bibliography_continuation_attempted_at: nowIso,
                bibliography_continuation_incomplete_at: undefined,
              }),
        }
      : {}),
    ...(continuationXEnumerationComplete !== null
      ? { x_articles_enumeration_complete: continuationXEnumerationComplete }
      : {}),
    bibliography_exhausted:
      updatedLedgers.nextArchiveUrls.length === 0 &&
      shouldRunContinuationDiscovery &&
      continuationDeepSearchSucceeded &&
      continuationAddedCount === 0 &&
      mergedArticles.some((article) => {
        const kind = normalizeAuthorContentKind(article.content_kind, {
          url: article.url,
          title: article.title,
          audioUrl: article.audio_url,
        });
        return kind === "article" || kind === "newsletter" || kind === "x_article";
      }),
    ...(xInlinePositiveClosure ? { x_articles_enumeration_complete: true } : {}),
    updated_at: nowIso,
  };

  if (env?.CONTENT_BUCKET) {
    await saveAuthorRegistryRecord(env, updatedRecord, { ctx });
  }
  scheduleDjangoAuthorSync(env, updatedRecord, {
    ctx,
    publicAvatarUrl: resolvePublicAvatarUrl(updatedRecord, request.url, env),
  });

  const updatedFiltered = filterByKind(mergedArticles);
  const slice = updatedFiltered.slice(offset, offset + limit);
  const catalogAdvanced = mergedArticles.length > existingArticles.length;
  const continuationHasMore =
    shouldRunContinuationDiscovery &&
    continuationAddedCount > 0 &&
    catalogAdvanced &&
    updatedRecord.bibliography_exhausted !== true;
  // Deadlock invariant: when the slice is empty but structured continuation tokens remain
  // unconsumed, the page MUST NOT echo the same numeric cursor — the client would re-request
  // the same offset forever. Emit the v2 watermark retry cursor with an explicit incomplete
  // signal; the retry re-enters this path and either consumes tokens inline or revalidates.
  const structuredTokensRemain = updatedLedgers.nextArchiveUrls.some((entry) =>
    typeof entry === "string" && /^(?:deepwalk|x-articles|ledger-overflow):\/\//i.test(entry)
  );
  const emptySliceTokensOpen =
    slice.length === 0 && structuredTokensRemain && updatedRecord.bibliography_exhausted !== true;
  const continuationRetryable =
    (shouldRunContinuationDiscovery &&
      continuationEvidenceIncomplete &&
      updatedRecord.bibliography_exhausted !== true) ||
    (xInlineIncomplete && updatedRecord.bibliography_exhausted !== true) ||
    emptySliceTokensOpen;
  const xTerminalClosure =
    xInlinePositiveClosure &&
    updatedLedgers.nextArchiveUrls.length === 0 &&
    updatedFiltered.length <= offset + slice.length;
  const exactFrontierAfterFetch =
    !xTerminalClosure &&
    slice.length > 0 &&
    updatedFiltered.length === offset + slice.length &&
    continuationKindAllowed &&
    continuationChannelAvailable &&
    updatedRecord.bibliography_exhausted !== true &&
    mergedArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES &&
    !continuationCursorExhausted &&
    canRunContinuationDiscovery(mergedArticles.length);
  const hasMore =
    !xTerminalClosure &&
    (updatedFiltered.length > offset + slice.length ||
      continuationHasMore ||
      continuationRetryable ||
      exactFrontierAfterFetch ||
      (updatedLedgers.nextArchiveUrls.length > 0 &&
        mergedArticles.length < MAX_PERSISTED_AUTHOR_ARTICLES));
  const advancedFilteredCursor = String(offset + slice.length);
  const nextCursor = hasMore
    ? continuationRetryable && slice.length === 0 && updatedFiltered.length <= offset
      ? `v2:${offset}:${mergedArticles.length}`
      : slice.length === 0 && continuationHasMore && updatedFiltered.length <= offset
        ? `v2:${offset}:${mergedArticles.length}`
        : advancedFilteredCursor
    : null;
  const { contentKinds, sourceDomains } = computeAuthorArticleFacets(mergedArticles);

  const payload: AuthorArticlesPagePayload = {
    author_id: updatedRecord.author_id,
    articles: slice,
    article_count: updatedRecord.article_count,
    returned_count: slice.length,
    cursor: String(offset),
    next_cursor: nextCursor,
    has_more: hasMore,
    works_snapshot_hash: updatedRecord.works_snapshot_hash ?? null,
    works_reconcile_revision: updatedRecord.works_reconcile_revision ?? 0,
    fetched_new_count: addedCount,
    served_from_cache: false,
    content_kinds: contentKinds,
    source_domains: sourceDomains,
    ...(continuationRetryable
      ? {
          continuation_incomplete: true,
          retry_after_seconds: Math.ceil(CONTINUATION_INCOMPLETE_RETRY_TTL_MS / 1000),
        }
      : {}),
  };
  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "public, max-age=120",
      "X-ReaderPod-Author-Cache": "MISS",
    },
  });
}

/**
 * `GET /v1/authors/resolve?domain=&author=&author_id=&handle=&url=&refresh=`
 * Registry-first (<100ms) read-through with 24h SWR, falling back on cold miss to
 * Layer 1 (RSSHub/Native RSS) -> Layer 2 (Firecrawl Cloud) -> Layer 3 (Registry + R2 Avatar CDN).
 */
export async function handleAuthorResolve(
  request: Request,
  ctx?: ExecutionContext,
  env?: AuthorResolveEnv
): Promise<Response> {
  const reqUrl = new URL(request.url);
  const rawAuthorId = (reqUrl.searchParams.get("author_id") || "").trim();
  const rawDomain = reqUrl.searchParams.get("domain");
  const rawAuthor = (reqUrl.searchParams.get("author") || "").trim();
  const rawHandle = reqUrl.searchParams.get("handle");
  const rawArticleUrl = reqUrl.searchParams.get("url");
  const bypassCache = reqUrl.searchParams.get("refresh") === "1";

  if (rawAuthorId && !rawDomain && !rawArticleUrl && !bypassCache) {
    return handleAuthorById(request, rawAuthorId, ctx, env);
  }

  const domain = normalizeDomain(rawDomain, rawArticleUrl);
  if (!domain) {
    return Response.json(
      {
        code: "INVALID_DOMAIN",
        message: "A valid public domain or url query parameter is required.",
      },
      { status: 400 }
    );
  }

  // 1. Layer 3 Author Registry Read-Through FIRST (<100ms, strict composite key isolation)
  if (!bypassCache && env?.CONTENT_BUCKET) {
    const lookup = await lookupAuthorRegistry(env, {
      authorId: rawAuthorId || undefined,
      domain,
      authorName: rawAuthor || undefined,
      handle: rawHandle || undefined,
    });

    if (lookup.hit && lookup.record) {
      if (lookup.didAutoHeal) {
        await saveAuthorRegistryRecord(env, lookup.record, { ctx });
      }
      if (lookup.isStale) {
        const enqueuePromise = enqueueAuthorEnrichJob(
          env,
          {
            authorId: lookup.record.author_id,
            domain: lookup.record.domain,
            authorName: rawAuthor || lookup.record.display_name,
            articleUrl: rawArticleUrl,
            handle: rawHandle,
            trigger: "stale_revalidate",
            forceRefresh: true,
          },
          ctx
        ).catch(() => {});
        if (ctx && typeof ctx.waitUntil === "function") {
          ctx.waitUntil(enqueuePromise);
        } else {
          await enqueuePromise;
        }
        const stalePayload = formatRegistryRecordAsPayload(lookup.record, {
          requestUrl: request.url,
          env,
          fromCache: true,
          staleWhileRevalidate: true,
        });
        return buildAuthorJsonResponse(stalePayload, "STALE");
      }

      await enqueueIncompleteAuthorRevalidation(lookup.record, env, ctx, {
        articleUrl: rawArticleUrl,
        handle: rawHandle,
      });

      const freshPayload = formatRegistryRecordAsPayload(lookup.record, {
        requestUrl: request.url,
        env,
        fromCache: true,
        staleWhileRevalidate: false,
      });
      return buildAuthorJsonResponse(freshPayload, "HIT");
    }
  }

  // 2. Cold Miss (or explicit refresh=1): Run Layer 1 -> Layer 2 -> Layer 3 persistence
  const payload = await enrichAuthorAndPersist(
    {
      domain,
      authorName: rawAuthor,
      handle: rawHandle,
      articleUrl: rawArticleUrl,
      existingAuthorId: rawAuthorId || null,
    },
    env,
    ctx,
    request.url
  );
  return buildAuthorJsonResponse(payload, "MISS");
}

/**
 * `POST /v1/authors/enrich` — Triggers either immediate enrichment or async queue dispatch.
 */
export async function handleAuthorEnrichRequest(
  request: Request,
  ctx?: ExecutionContext,
  env?: AuthorResolveEnv
): Promise<Response> {
  if (request.method !== "POST") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use POST /v1/authors/enrich" },
      { status: 405, headers: { Allow: "POST" } }
    );
  }

  let body: {
    author_id?: string;
    domain?: string;
    author?: string;
    author_name?: string;
    handle?: string;
    url?: string;
    article_url?: string;
    async?: boolean;
    force_refresh?: boolean;
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json(
      { code: "INVALID_JSON", message: "Request body must be valid JSON." },
      { status: 400 }
    );
  }

  const authorName = (body.author_name || body.author || "").trim();
  const articleUrl = (body.article_url || body.url || "").trim() || null;
  const domain = normalizeDomain(body.domain, articleUrl);
  if (!domain) {
    return Response.json(
      { code: "INVALID_DOMAIN", message: "A valid public domain or url is required." },
      { status: 400 }
    );
  }

  if (body.async === true && env?.IMPORT_QUEUE) {
    const authorId =
      body.author_id?.trim() ||
      (await computeCompositeAuthorId(domain, authorName, false, body.handle));
    const result = await enqueueAuthorEnrichJob(
      env,
      {
        authorId,
        domain,
        authorName,
        articleUrl,
        handle: body.handle ?? null,
        trigger: "manual_enrich",
        forceRefresh: body.force_refresh !== false,
        bypassDedup: body.force_refresh !== false,
      },
      ctx
    );
    return Response.json(
      {
        ok: true,
        queued: result.enqueued,
        reason: result.reason,
        author_id: authorId,
        idempotency_key: result.idempotencyKey ?? null,
      },
      { status: 202, headers: { "Cache-Control": "no-store" } }
    );
  }

  const payload = await enrichAuthorAndPersist(
    {
      domain,
      authorName,
      handle: body.handle ?? null,
      articleUrl,
      existingAuthorId: body.author_id ?? null,
    },
    env,
    ctx,
    request.url
  );
  return Response.json(payload, {
    status: 200,
    headers: { "Cache-Control": "no-store" },
  });
}

/**
 * Queue consumer for `kind: "author_enrich"` messages dispatched on `IMPORT_QUEUE`.
 */
export async function handleAuthorEnrichQueue(
  messages: ReadonlyArray<Message<AuthorEnrichQueueMessage>>,
  env: AuthorResolveEnv,
  ctx?: ExecutionContext,
  options?: { wallClockBudgetMs?: number; startReserveMs?: number; chunkStopReserveMs?: number }
): Promise<{ processed: number; succeeded: number; retried: number; dropped: number }> {
  return processAuthorEnrichQueueBatch(messages, env, ctx, async (msg, regEnv, execCtx, deadlineMs) => {
    const resolveEnv = authorResolveEnvironmentForQueueTrigger(regEnv as AuthorResolveEnv, msg.trigger, {
      disablePaidFallback: msg.disablePaidFallback === true,
    });
    // Same-author in-flight lease backed by R2 CAS (create-if-absent / etagMatches, same
    // primitive as discover-metadata task records). Pre-enqueued initial + delayed revalidate
    // messages can become visible concurrently under production queue semantics; overlap must
    // become reschedule, never duplicate concurrent read-merge-write enrichment. Contention
    // throws into the batch retry path (production-shaped requeue). Freshness (30min) bounds
    // crash residue so a dead worker never permanently suppresses revalidation.
    // Checkpoint idempotency: at-least-once delivery can surface stale or duplicate
    // deadline-continuation messages after the ledger has advanced or drained. Compare the
    // message fingerprint against the CURRENT exact ledger fingerprint; mismatch (or a
    // drained ledger) means this delivery is obsolete — return without enriching, before
    // any lease acquisition or upstream work. A matching fingerprint falls through to the
    // normal lease/enrichment path, so exactly one live continuation runs per checkpoint.
    if (msg.trigger === "deadline_continuation" && typeof msg.continuationCheckpoint === "string" && resolveEnv.CONTENT_BUCKET) {
      const preLookup = await lookupAuthorRegistry(resolveEnv, {
        authorId: msg.authorId,
        domain: msg.domain,
        authorName: msg.authorName,
        handle: msg.handle,
      }).catch(() => null);
      const currentLedger = Array.isArray(preLookup?.record?.next_archive_urls) ? preLookup.record.next_archive_urls : [];
      const currentFingerprint = currentLedger.length > 0 ? await continuationLedgerFingerprint(currentLedger) : null;
      if (!currentFingerprint || currentFingerprint !== msg.continuationCheckpoint) {
        return;
      }
    }
    const leaseToken = `${Date.now().toString(36)}-${crypto.randomUUID()}`;
    const leaseKeyId = msg.authorId ?? (await computeCompositeAuthorId(msg.domain, msg.authorName, false, msg.handle ?? null));
    const leaseKey = `authors/enrich-leases/v1/${leaseKeyId}.json`;
    const leaseBucket = resolveEnv.CONTENT_BUCKET;
    const readLeaseJson = async (obj: { text(): Promise<string> } | null) => {
      if (!obj) return null;
      try { return JSON.parse(await obj.text()); } catch { return null; }
    };
    let leaseHeld = false;
    if (leaseBucket) {
      const nowMs = Date.now();
      const freshMs = 30 * 60 * 1000;
      const priorObj = await leaseBucket.get(leaseKey).catch(() => null);
      const prior = await readLeaseJson(priorObj);
      if (prior && typeof prior.started_ms === "number" && nowMs - prior.started_ms < freshMs) {
        throw new Error(`author_enrich_lease_contention:${leaseKeyId}`);
      }
      const putResult = await leaseBucket.put(
        leaseKey,
        JSON.stringify({ token: leaseToken, started_ms: nowMs, trigger: msg.trigger || null }),
        conditionalWriteOptions(priorObj)
      ).catch(() => null);
      if (putResult === null) {
        throw new Error(`author_enrich_lease_contention:${leaseKeyId}`);
      }
      leaseHeld = true;
    }
    const releaseLease = async () => {
      if (!leaseBucket || !leaseHeld) return;
      const rb = await readLeaseJson(await leaseBucket.get(leaseKey).catch(() => null));
      if (rb && rb.token === leaseToken) await leaseBucket.delete(leaseKey).catch(() => {});
    };
    try {
    // Skip redundant re-enrichment when a fresh (<24h) Registry record already exists.
    // Manual force-refresh jobs bypass this check, but strategy-upgrade incomplete revalidation
    // must still stop if a concurrent run has already written a current-version terminal record.
    if ((!msg.forceRefresh || msg.trigger === "incomplete_revalidate") && resolveEnv.CONTENT_BUCKET) {
      const existing = await lookupAuthorRegistry(resolveEnv, {
        authorId: msg.authorId,
        domain: msg.domain,
        authorName: msg.authorName,
        handle: msg.handle,
      });
      if (existing.hit && existing.isFresh && existing.record) {
        const needsIncompleteBackfill = shouldRevalidateIncompleteAuthorRecord(existing.record);
        if (msg.trigger === "incomplete_revalidate") {
          if (!needsIncompleteBackfill) {
            return;
          }
        } else if (!needsIncompleteBackfill) {
          if (
            existing.record.bibliography_exhausted === true ||
            (existing.record.avatar_r2_key && existing.record.articles.length >= MIN_SUFFICIENT_ARTICLES)
          ) {
            return;
          }
        }
      }
    }

    await enrichAuthorAndPersist(
      {
        domain: msg.domain,
        authorName: msg.authorName,
        handle: msg.handle ?? null,
        articleUrl: msg.articleUrl ?? null,
        profileUrl: msg.profileUrl ?? null,
        homepageUrl: msg.homepageUrl ?? null,
        feedUrl: msg.feedUrl ?? null,
        seedFeedUrls: msg.seedFeedUrls || [],
        seedArticleUrls: msg.seedArticleUrls || [],
        existingAuthorId: msg.authorId ?? null,
        deadlineMs: typeof deadlineMs === "number" ? deadlineMs : null,
      },
      resolveEnv,
      execCtx,
      resolveEnv.PUBLIC_API_ORIGIN || null
    );

    // Deadline-continuation chaining: if this chunk hit the invocation wall clock and
    // the persisted ledger still carries resumable continuation state, enqueue the exact
    // continuation NOW (small delay) rather than waiting for the 30-minute incomplete
    // revalidation wave. Terminal exhaustion leaves an empty ledger and chains nothing.
    // Loop safety: the checkpoint fingerprint is the drained ledger state itself — a chunk
    // that makes no progress persists an identical ledger, but page/transport-level retry
    // budgets inside the walk eventually convert stuck cursors into terminal or
    // transport-incomplete states rather than infinite identical continuation.
    // Semantic chaining: whenever the persisted record still carries an open continuation
    // ledger, the work is definitionally unfinished — chain the next chunk immediately
    // instead of waiting for the 30-minute revalidation fallback. This is not gated on
    // wall-clock proximity: a short final chunk that exits quickly with open state chains
    // exactly the same way. Loop safety comes from terminal exhaustion (empty ledger chains
    // nothing), checkpoint fingerprint staleness (obsolete deliveries ack without work),
    // and walk-level retry budgets converting stuck cursors into terminal states.
    if (resolveEnv.CONTENT_BUCKET) {
      const ledgerLookup = await lookupAuthorRegistry(resolveEnv, {
        authorId: msg.authorId,
        domain: msg.domain,
        authorName: msg.authorName,
        handle: msg.handle,
      }).catch(() => null);
      const ledger = Array.isArray(ledgerLookup?.record?.next_archive_urls) ? ledgerLookup.record.next_archive_urls : [];
      if (ledgerLookup?.record && ledger.length > 0) {
        const checkpointFingerprint = await continuationLedgerFingerprint(ledger);
        // Hot-chain depth cap: a permanently transport-incomplete cursor (e.g. a source
        // stuck at 429) must not chain at 5-second cadence forever. Beyond the cap the
        // chain stops and the 30-minute incomplete revalidation wave resumes cadence —
        // the ledger is still open, so work is never lost, only slowed.
        const nextDepth = (typeof msg.continuationDepth === "number" ? msg.continuationDepth : 0) + 1;
        if (nextDepth <= 50) {
        await enqueueAuthorDeadlineContinuation(resolveEnv, {
          continuationDepth: nextDepth,
          authorId: ledgerLookup.record.author_id,
          domain: msg.domain,
          authorName: msg.authorName,
          articleUrl: msg.articleUrl ?? null,
          handle: msg.handle ?? null,
          profileUrl: msg.profileUrl ?? null,
          homepageUrl: msg.homepageUrl ?? null,
          feedUrl: msg.feedUrl ?? null,
          seedFeedUrls: msg.seedFeedUrls ?? null,
          seedArticleUrls: msg.seedArticleUrls ?? null,
          disablePaidFallback: msg.disablePaidFallback === true,
          checkpointFingerprint,
          delaySeconds: 5,
        }).catch(() => null);
        }
      }
    }

    // Enrichment completion must always leave a registry record. Some legitimate paths
    // (for example a byline-less personal feed where zero articles can be authorship-
    // verified) otherwise finish successfully without persisting anything, which the
    // cold-start admission report then surfaces as missing_registry_record — an
    // unreconcilable state. Persisting a minimal incomplete record keeps the ledger
    // truthful: the candidate exists, verification produced nothing, and incomplete
    // revalidation can retry it in later waves.
    if (resolveEnv.CONTENT_BUCKET) {
      const postLookup = await lookupAuthorRegistry(resolveEnv, {
        domain: msg.domain,
        authorName: msg.authorName,
        handle: msg.handle,
      });
      if (!postLookup.hit) {
        const nowIso = new Date().toISOString();
        const authorId = await computeCompositeAuthorId(msg.domain, msg.authorName, false, msg.handle ?? null);
        await saveAuthorRegistryRecord(
          resolveEnv,
          {
            schema_version: 2,
            author_id: authorId,
            domain: msg.domain,
            display_name: msg.authorName,
            normalized_name: normalizeAuthorKeyName(msg.authorName),
            is_personal_site: false,
            avatar_source_url: null,
            avatar_r2_key: null,
            avatar_source: "none",
            avatar_license: null,
            avatar_attribution: null,
            feed_url: msg.feedUrl ?? null,
            profile_url: msg.profileUrl ?? null,
            rsshub_route: null,
            source_feeds: [],
            bio: null,
            same_as: [],
            articles: [],
            article_count: 0,
            fetched_page_urls: [],
            next_archive_urls: [],
            source: "cold_start_zero_verification",
            enrichment_layer: "none",
            enrichment_status: "failed",
            identity_conflict: false,
            bibliography_exhausted: false,
            cached_at: nowIso,
            updated_at: nowIso,
          },
          { ctx: execCtx }
        );
      }
    }
    } finally {
      await releaseLease();
    }
  }, options);
}

export const MAX_AUTHOR_BATCH_LOOKUP = 30;
const AUTHOR_BATCH_CONCURRENCY = 12;

export interface AuthorBatchLookupRequestItem {
  key?: string;
  author_id?: string | null;
  domain?: string | null;
  author_name?: string | null;
  handle?: string | null;
}

export interface AuthorBatchLookupResultItem {
  key: string;
  author_id: string | null;
  found: boolean;
  domain: string;
  display_name: string | null;
  is_personal_site: boolean;
  avatar_url: string | null;
  avatar_source: AuthorAvatarSource;
  feed_url: string | null;
  stale_while_revalidate: boolean;
  cached_at: string | null;
}

export interface AuthorBatchLookupResponsePayload {
  results: AuthorBatchLookupResultItem[];
  checked_count: number;
  hit_count: number;
  read_only: true;
}

function resolveVerifiedWriterAvatarUrl(
  record: AuthorRegistryRecord,
  requestUrl: string | null | undefined,
  env: AuthorResolveEnv | undefined
): string | null {
  const source = (record.avatar_source || record.source || "none").trim().toLowerCase();
  if (source === "multi_author_publication" || source === "none") {
    return null;
  }
  if (!record.is_personal_site && (source === "apple_touch_icon" || source === "unavatar_domain")) {
    return null;
  }
  const publicUrl = resolvePublicAvatarUrl(record, requestUrl, env);
  if (!publicUrl) return null;
  if (publicUrl.includes("/v1/authors/avatar/")) {
    return publicUrl;
  }
  if (isLikelyLogoOrIconImageUrl(publicUrl, true)) {
    return null;
  }
  return publicUrl;
}

/**
 * `POST /v1/authors/batch` — Bounded (<100ms) read-only R2 Author Registry batch hydration.
 *
 * Guarantees (Issues #12 & #48):
 * - Hard cap of `MAX_AUTHOR_BATCH_LOOKUP` (30) items per request.
 * - Strictly R2 read-only: ZERO upstream HTTP scrapes, ZERO RSSHub container wakes,
 *   ZERO Firecrawl / paid API calls, and ZERO queue write storms on scroll.
 * - Strictly isolates writers by canonical `author_id` or composite `(domain, normalized_name)`.
 * - Strips publisher logos / favicons so writers NEVER inherit brand icons as portraits.
 */
export async function handleAuthorBatchLookup(
  request: Request,
  env?: AuthorResolveEnv
): Promise<Response> {
  if (request.method !== "POST") {
    return Response.json(
      { code: "METHOD_NOT_ALLOWED", message: "Use POST /v1/authors/batch" },
      { status: 405, headers: { Allow: "POST" } }
    );
  }

  let body: { authors?: unknown };
  try {
    body = (await request.json()) as { authors?: unknown };
  } catch {
    return Response.json(
      { code: "INVALID_JSON", message: "Request body must be valid JSON." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (!Array.isArray(body?.authors) || body.authors.length === 0) {
    return Response.json(
      { code: "INVALID_BATCH", message: "Body must include a non-empty 'authors' array." },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  if (body.authors.length > MAX_AUTHOR_BATCH_LOOKUP) {
    return Response.json(
      {
        code: "BATCH_LIMIT_EXCEEDED",
        message: `At most ${MAX_AUTHOR_BATCH_LOOKUP} authors may be queried per batch request.`,
      },
      { status: 400, headers: { "Cache-Control": "no-store" } }
    );
  }

  const normalizedInputs: Array<{
    key: string;
    dedupKey: string;
    authorId: string | null;
    domain: string;
    authorName: string;
    handle: string | null;
  }> = [];

  for (let idx = 0; idx < body.authors.length; idx += 1) {
    const raw = body.authors[idx] as AuthorBatchLookupRequestItem | null | undefined;
    if (!raw || typeof raw !== "object") continue;
    const rawAuthorId = typeof raw.author_id === "string" ? raw.author_id.trim().toLowerCase() : "";
    const validAuthorId = /^[a-z0-9-]{8,64}$/.test(rawAuthorId) ? rawAuthorId : null;
    const domain = normalizeDomain(raw.domain ?? null, null) || "";
    const authorName = typeof raw.author_name === "string" ? raw.author_name.trim() : "";
    const handle =
      typeof raw.handle === "string" && raw.handle.trim()
        ? raw.handle.trim().replace(/^@+/, "").toLowerCase()
        : null;
    if (!validAuthorId && (!domain || (!authorName && !handle))) {
      continue;
    }
    const key =
      typeof raw.key === "string" && raw.key.trim()
        ? raw.key.trim()
        : validAuthorId || `${domain}::${normalizeAuthorKeyName(authorName || handle || "")}`;
    const dedupKey = validAuthorId
      ? `id:${validAuthorId}|${domain}|${normalizeAuthorKeyName(authorName)}`
      : `writer:${domain}|${normalizeAuthorKeyName(authorName)}|${handle || ""}`;
    normalizedInputs.push({
      key,
      dedupKey,
      authorId: validAuthorId,
      domain,
      authorName,
      handle,
    });
  }

  const uniqueRequests = new Map<string, (typeof normalizedInputs)[number]>();
  for (const item of normalizedInputs) {
    if (!uniqueRequests.has(item.dedupKey)) {
      uniqueRequests.set(item.dedupKey, item);
    }
  }

  const uniqueEntries = Array.from(uniqueRequests.entries());
  const lookupCache = new Map<string, AuthorBatchLookupResultItem>();
  const nowMs = Date.now();

  for (let i = 0; i < uniqueEntries.length; i += AUTHOR_BATCH_CONCURRENCY) {
    const wave = uniqueEntries.slice(i, i + AUTHOR_BATCH_CONCURRENCY);
    const settled = await Promise.all(
      wave.map(async ([dedupKey, item]) => {
        const lookup = env?.CONTENT_BUCKET
          ? await lookupAuthorRegistry(
              env,
              {
                authorId: item.authorId,
                domain: item.domain || null,
                authorName: item.authorName || null,
                handle: item.handle,
              },
              nowMs
            )
          : { hit: false, record: null, isFresh: false, isStale: false, matchedBy: "none" as const };

        const rec = lookup.hit ? lookup.record : null;
        const nameConflicts = Boolean(
          rec && item.authorName && rec.display_name && namesConflict(item.authorName, rec.display_name)
        );
        const validRec = rec && !nameConflicts ? rec : null;

        if (validRec) {
          const verifiedAvatarUrl = resolveVerifiedWriterAvatarUrl(validRec, request.url, env);
          const result: AuthorBatchLookupResultItem = {
            key: item.key,
            author_id: validRec.author_id,
            found: true,
            domain: validRec.domain,
            display_name: validRec.display_name,
            is_personal_site: Boolean(validRec.is_personal_site),
            avatar_url: verifiedAvatarUrl,
            avatar_source: verifiedAvatarUrl
              ? ((validRec.avatar_source || validRec.source || "none") as AuthorAvatarSource)
              : "none",
            feed_url: validRec.feed_url ?? null,
            stale_while_revalidate: Boolean(lookup.isStale),
            cached_at: validRec.cached_at ?? null,
          };
          return [dedupKey, result] as const;
        }

        const deterministicId =
          item.authorId ||
          (item.domain && (item.authorName || item.handle)
            ? await computeCompositeAuthorId(item.domain, item.authorName || null, false, item.handle)
            : null);

        const missResult: AuthorBatchLookupResultItem = {
          key: item.key,
          author_id: deterministicId,
          found: false,
          domain: item.domain,
          display_name: item.authorName || null,
          is_personal_site: false,
          avatar_url: null,
          avatar_source: "none",
          feed_url: null,
          stale_while_revalidate: false,
          cached_at: null,
        };
        return [dedupKey, missResult] as const;
      })
    );
    for (const [dedupKey, result] of settled) {
      lookupCache.set(dedupKey, result);
    }
  }

  const results: AuthorBatchLookupResultItem[] = [];
  let hitCount = 0;
  for (const item of normalizedInputs) {
    const resolved = lookupCache.get(item.dedupKey);
    if (!resolved) continue;
    if (resolved.found) hitCount += 1;
    results.push({ ...resolved, key: item.key });
  }

  const payload: AuthorBatchLookupResponsePayload = {
    results,
    checked_count: results.length,
    hit_count: hitCount,
    read_only: true,
  };

  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "public, max-age=300",
      "X-ReaderPod-Author-Batch": "READ_ONLY_R2",
    },
  });
}
import { conditionalWriteOptions } from "./discover-metadata";

