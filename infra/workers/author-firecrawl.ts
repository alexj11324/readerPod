import { authorDeadlineReached, authorDelay, authorFetch, authorRemainingBudgetMs } from "./author-budget";
/**
 * Author Registry V2 — Layer 2: Firecrawl Cloud v2 Unified Acquisition Provider (Strategy A)
 *
 * Fallback ONLY when Layer 1 (Serverless RSSHub / RSSHub Radar / Native RSS / free podcasts) is
 * unsupported or returns insufficient data (missing avatar OR fewer than FIRECRAWL_TRIGGER_MIN_ARTICLES=20
 * works). Once triggered, backfills up to TARGET_INITIAL_ARTICLES=20+ cross-platform works.
 *
 * Strategy A upgrades (ADR-0020 Addendum & AGENTS.md D9):
 *   1. Official Firecrawl v2 API (`/v2/search`, `/v2/scrape`, `/v2/map`, `/v2/batch/scrape`, `/v2/crawl`):
 *      (a) Primary: Cloudflare AI Gateway Custom Provider BYOK (`CF_AIG_TOKEN` + `CF_AIG_FIRECRAWL_PROVIDER`,
 *          `https://gateway.ai.cloudflare.com/v1/{accountId}/{gatewayId}/{providerSlug}/v2/{endpoint}`
 *          with `cf-aig-authorization` and NO `Authorization` header so AI Gateway injects the BYOK key).
 *      (b) Fallback: Direct Firecrawl Cloud (`https://api.firecrawl.dev/v2/{endpoint}`) authenticated
 *          via `Authorization: Bearer <env.FIRECRAWL_API_KEY>`.
 *      (c) Fail-closed gracefully when neither is configured (0 outbound calls, 0 thrown exceptions).
 *   2. 80% cost reduction via `/v2/scrape` with `formats: ["markdown", "links"]` (1 credit/page vs 5 credits
 *      for JSON LLM extraction) + deterministic Markdown/Links archive parser extracting 20-30+ real works,
 *      per-item `source_domain`, `content_kind`, author metadata, and unseen pagination `nextArchiveUrls`.
 *   3. Zero duplicate credits via persistent `fetchedPageUrls` ledger — NEVER calls `/v2/scrape`,
 *      `/v2/batch/scrape`, or `/v2/crawl` on any URL already present in `fetchedPageUrls`.
 *   4. Cross-web multi-platform + podcast discovery (`/v2/search` strictly capped at total limit <= 10 =
 *      2 credits max, supporting v2 `sources: [{ type: "web" }, { type: "news" }]` with per-source limit
 *      splitting so total results never exceed 10; NO single-site `[cleanDomain]` lock for non-X authors).
 *   5. Bounded batched Jev (`typesafe/jev-1.14.0`) attribution checks for uncertain
 *      cross-web/profile candidates; exact evidence is deterministic and model/API failure
 *      is preserved as unevaluated rather than treated as a negative verdict.
 *   6. Incremental bottom-scroll archive fetcher (`fetchNextAuthorArchivePagesViaFirecrawl`) for R2 pagination.
 *
 * Strict compliance invariants (ADR-0020 & AGENTS.md D9):
 *   - ZERO Exa API calls, ZERO Firecrawl Local calls, ZERO per-publisher API clients,
 *     ZERO hardcoded editorial newspaper/magazine domain lists.
 */

import { edgeAIGatewayMetadata } from "./ai/gateway-metadata";
import {
  callJevSystemOne,
  isJevConfigured,
  type JevEnv,
  type JevQuestion,
} from "./jev";
import { isExcludedAuthorWork, isRetiredSubstackArchive, shouldStripArticleQueryParam } from "./author-url";
import {
  sanitizeAuthorDisplayName,
  sanitizeAuthorFeedSourceName,
  sanitizeVerifiedAuthorBio,
} from "./author-hygiene";
import { validateSafePublicHttpUrl } from "./url-safety";

export const FIRECRAWL_CLOUD_BASE_URL = "https://api.firecrawl.dev/v2" as const;
export const DEFAULT_CF_AIG_ACCOUNT_ID = "d8f6630c7869111a5139bc5ed4d24ace" as const;
export const DEFAULT_CF_AIG_GATEWAY_ID = "readerpod-ai-gateway" as const;
export const FIRECRAWL_TRIGGER_MIN_ARTICLES = 20 as const;
export const TARGET_INITIAL_ARTICLES = 20 as const;
export const MAX_FIRECRAWL_SEARCH_LIMIT = 10 as const;
export const MAX_DISCOVERED_PROFILE_SCRAPES = 4 as const;
export const MAX_TARGETED_BIBLIOGRAPHY_EXTRA_PROFILE_SCRAPES = 2 as const;

export type FirecrawlEndpointName =
  | "search"
  | "scrape"
  | "map"
  | "batch_scrape"
  | "crawl"
  | "monitor";

export type FirecrawlTransportMode = "cf_ai_gateway_byok" | "direct" | "unconfigured";

export type FirecrawlContentKind = "article" | "book" | "podcast" | "newsletter" | "x_article" | "video" | "discussion" | "qanda" | "excluded_non_article";

export interface FirecrawlResolvedTransport {
  mode: FirecrawlTransportMode;
  baseUrl: string;
  headers: Record<string, string>;
  providerSlug?: string;
}

export interface FirecrawlEnv extends JevEnv {
  CF_AIG_FIRECRAWL_PROVIDER?: string;
  CF_AIG_TOKEN?: string;
  CF_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AIG_GATEWAY_ID?: string;
  CF_AI_GATEWAY_ID?: string;
  CF_AIG_BYOK_ALIAS?: string;
  FIRECRAWL_API_KEY?: string;
}

function countTextualFirecrawlWorks(
  articles: ReadonlyArray<Pick<FirecrawlAuthorArticle, "title" | "url" | "summary" | "audio_url" | "content_kind">>
): number {
  return articles.filter((article) => {
    const kind =
      article.content_kind ||
      classifyFirecrawlContentKind(article.url, article.title, article.summary, article.audio_url);
    return kind === "article" || kind === "newsletter" || kind === "x_article";
  }).length;
}

export interface FirecrawlAuthorArticle {
  title: string;
  url: string;
  published_at: string | null;
  summary: string | null;
  source_name: string | null;
  source_domain?: string | null;
  cover_image_url: string | null;
  author_name?: string | null;
  content_kind?: FirecrawlContentKind;
  audio_url?: string | null;
  x_article_verified?: boolean;
  /** Internal attribution evidence extracted from the candidate work page; never required by clients. */
  page_evidence?: string | null;
  /** Internal verification state: the candidate page could not be fetched for attribution evidence. */
  page_evidence_fetch_failed?: boolean;
  firecrawl_evidence_retryable?: boolean;
}

export type FirecrawlSearchSourceType = "web" | "news" | "images";

export interface FirecrawlSearchSourceObject {
  type: FirecrawlSearchSourceType;
}

export interface FirecrawlSearchOptions {
  query: string;
  limit?: number;
  domains?: string[];
  tbs?: string;
  sources?: Array<FirecrawlSearchSourceType | FirecrawlSearchSourceObject>;
  categories?: Array<"web" | "news" | "images" | "github" | "research">;
  scrapeOptions?: {
    formats?: Array<string | Record<string, unknown>>;
    onlyMainContent?: boolean;
  };
  timeoutMs?: number;
}

export interface FirecrawlSearchResultItem {
  title: string;
  url: string;
  description: string | null;
  publishedAt: string | null;
  imageUrl: string | null;
  author: string | null;
  category?: string;
  markdown?: string | null;
}

export interface FirecrawlSearchResponse {
  ok: boolean;
  results: FirecrawlSearchResultItem[];
  images: Array<{ title: string; imageUrl: string; url: string }>;
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlScrapeAuthorOptions {
  authorName?: string | null;
  isPersonalSite?: boolean;
  fetchedPageUrls?: Iterable<string>;
  useJsonMode?: boolean;
  /** Include the scrape response's raw HTML so caller code can inspect head-level feed discovery links. */
  includeRawHtml?: boolean;
  timeoutMs?: number;
}

export interface FirecrawlScrapeAuthorResult {
  ok: boolean;
  url: string;
  display_name: string | null;
  bio: string | null;
  avatar_url: string | null;
  feed_url: string | null;
  same_as: string[];
  articles: FirecrawlAuthorArticle[];
  next_archive_urls?: string[];
  /** Bounded raw HTML used for head-level `<link rel="alternate">` feed discovery; not persisted. */
  rawHtml?: string | null;
  skippedAlreadyFetched?: boolean;
  httpStatus?: number;
  /** Target-page HTTP status reported by Firecrawl (`metadata.statusCode`), distinct from the Firecrawl API status. */
  pageStatusCode?: number;
  error?: string;
}

export interface FirecrawlMapOptions {
  search?: string;
  limit?: number;
  includeSubdomains?: boolean;
  timeoutMs?: number;
}

export interface FirecrawlMapResponse {
  ok: boolean;
  links: string[];
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlBatchScrapeOptions {
  authorName?: string | null;
  isPersonalSite?: boolean;
  fetchedPageUrls?: Iterable<string>;
  useJsonMode?: boolean;
  maxPollAttempts?: number;
  pollIntervalMs?: number;
  timeoutMs?: number;
}

export interface FirecrawlBatchScrapeResponse {
  ok: boolean;
  jobId?: string;
  pages: FirecrawlScrapeAuthorResult[];
  articles: FirecrawlAuthorArticle[];
  fetchedPageUrls?: string[];
  nextArchiveUrls?: string[];
  skippedAlreadyFetchedCount?: number;
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlCrawlOptions {
  authorName?: string | null;
  isPersonalSite?: boolean;
  fetchedPageUrls?: Iterable<string>;
  useJsonMode?: boolean;
  limit?: number;
  maxDepth?: number;
  maxDiscoveryDepth?: number;
  includePaths?: string[];
  excludePaths?: string[];
  maxPollAttempts?: number;
  pollIntervalMs?: number;
  timeoutMs?: number;
}

export interface FirecrawlCrawlResponse {
  ok: boolean;
  jobId?: string;
  pages: FirecrawlScrapeAuthorResult[];
  articles: FirecrawlAuthorArticle[];
  fetchedPageUrls?: string[];
  nextArchiveUrls?: string[];
  skippedAlreadyFetched?: boolean;
  httpStatus?: number;
  error?: string;
}

export interface FirecrawlMonitorRequestPayload {
  url: string;
  formats: [
    "markdown",
    {
      type: "changeTracking";
      modes: Array<"git-diff" | "json">;
      schema: Record<string, unknown>;
      tag: string;
      prompt: string;
    },
  ];
}

export interface ParsedArchivePage {
  url: string;
  display_name: string | null;
  bio: string | null;
  avatar_url: string | null;
  feed_url: string | null;
  same_as: string[];
  articles: FirecrawlAuthorArticle[];
  nextArchiveUrls: string[];
}

export interface FirecrawlAuthorEnrichmentInput {
  authorName: string;
  domain: string;
  isPersonalSite: boolean;
  articleUrl?: string | null;
  profileUrl?: string | null;
  handle?: string | null;
  bio?: string | null;
  existingAvatarUrl?: string | null;
  existingArticlesCount?: number;
  existingArticleUrls?: string[];
  fetchedPageUrls?: string[];
  skipCrossWebSearch?: boolean;
  includePodcastSearch?: boolean;
  forceTrigger?: boolean;
  /** Bottom-scroll continuation mode: run cross-web/archive discovery even after the initial 20-work target. */
  forceCrossWebSearch?: boolean;
  maxArticles?: number;
}

export interface FirecrawlAuthorEnrichmentResult {
  usedFirecrawl: boolean;
  endpointsUsed: FirecrawlEndpointName[];
  displayName: string | null;
  bio: string | null;
  avatarUrl: string | null;
  avatarSource: "firecrawl_scrape" | "firecrawl_search" | null;
  feedUrl: string | null;
  profileUrl: string | null;
  sameAs: string[];
  articles: FirecrawlAuthorArticle[];
  fetchedPageUrls: string[];
  nextArchiveUrls: string[];
  jevVerifiedCount: number;
  /** True when at least one attribution candidate had no trustworthy verdict during this enrichment. */
  attributionIncomplete?: boolean;
  /** True when the targeted bibliographic query facets either ran successfully or were unnecessary. */
  targetedBibliographySearchCompleted?: boolean;
  /** True when targeted bibliographic search transport either ran successfully or was unnecessary. */
  targetedBibliographyQueriesCompleted?: boolean;
  /** True when the archive-map/pagination continuation stage ran in this enrichment. */
  archiveContinuationAttempted?: boolean;
  /** Exact high-precision targeted editorial archive URLs whose bounded scrape failed or was never attempted. */
  targetedEditorialArchiveFailures?: string[];
  /** Bounded raw HTML for high-precision targeted editorial archives, keyed by the exact archive URL scraped. */
  archiveHtmlByUrl?: Record<string, { html: string; finalUrl: string }>;
  monitorPayload: FirecrawlMonitorRequestPayload | null;
  errors: string[];
}

export interface FirecrawlIncrementalArchiveInput {
  authorName: string;
  domain: string;
  isPersonalSite: boolean;
  handle?: string | null;
  fetchedPageUrls?: string[];
  existingArticleUrls?: string[];
  maxPages?: number;
  maxArticles?: number;
  timeoutMs?: number;
}

export interface FirecrawlIncrementalArchiveResult {
  ok: boolean;
  usedFirecrawl: boolean;
  articles: FirecrawlAuthorArticle[];
  fetchedPageUrls: string[];
  newlyFetchedPageUrls: string[];
  nextArchiveUrls: string[];
  skippedAlreadyFetchedCount: number;
  errors: string[];
}

export interface JevCrossWebVerificationResult {
  usedJev: boolean;
  verifiedCount: number;
  accepted: FirecrawlAuthorArticle[];
  rejectedCount: number;
  /** Candidates with no trustworthy verdict (evidence budget overflow or failed Jev batch). */
  unevaluated: FirecrawlAuthorArticle[];
  /** True when at least one candidate could not be evaluated; destructive migrations must preserve those rows. */
  incomplete: boolean;
}

export const AUTHOR_PROFILE_JSON_SCHEMA: Record<string, unknown> = {
  type: "object",
  properties: {
    display_name: {
      type: "string",
      description: "Full display name of the individual human author or writer.",
    },
    bio: {
      type: "string",
      description: "Concise author biography (1-3 sentences) from this page.",
    },
    avatar_url: {
      type: "string",
      description:
        "Direct absolute HTTPS URL of the author's personal headshot/portrait photo (never a publication brand logo).",
    },
    feed_url: {
      type: "string",
      description: "Direct author-scoped RSS, Atom, or JSON Feed URL if present on this page.",
    },
    same_as: {
      type: "array",
      items: { type: "string" },
      description:
        "Verified external identity URLs for this author (personal website, Wikipedia, X/Twitter, GitHub, Mastodon, LinkedIn).",
    },
    articles: {
      type: "array",
      description: "Published articles, essays, or columns written by this specific author listed on this page.",
      items: {
        type: "object",
        properties: {
          title: { type: "string" },
          url: { type: "string" },
          published_at: { type: "string" },
          summary: { type: "string" },
          cover_image_url: { type: "string" },
          author_name: { type: "string" },
        },
        required: ["title", "url"],
      },
    },
  },
};

const DEFAULT_TIMEOUT_MS = 10_000;
const PROFILE_SCRAPE_TIMEOUT_MS = 16_000;
const MAX_BATCH_ARCHIVE_URLS = 5;
const MAX_ENRICHED_ARTICLES = 40;
const MAX_INITIAL_ARCHIVE_EXTRA_PAGES = 2;
const MAX_JEV_BATCH_CANDIDATES = 10;
const JEV_ATTRIBUTION_THRESHOLD = 0.7;

const PROFILE_URL_SEGMENT_RE =
  /\/(?:profile|profiles|author|authors|writer|writers|contributor|contributors|columnist|columnists|staff|people|journalist|journalists|by|user|users)\/[^/?#]+/i;
const NON_ARTICLE_DIRECTORY_PATH_RE =
  /(?:^|\/)(?:profile|profiles|author|authors|writer|writers|contributor|contributors|index\/contributors|topics?|tags?|category|categories|section|sections|search|about|contact|subscribe|subscriptions?|signin|sign-in|signup|sign-up|login|logout|account|myaccount|privacy|terms|legal|cookies|help|helpdesk|support|order-support|careers|jobs|advertise|press|publicity|media-kit|masthead|submissions?|permissions?|rights|shop|store|cart|checkout|orders|donate|sponsors?|imprints?|genres?|browse|reading-lists?|collections?|catalog|membership|accessibility|events?|faculty|departments?|academics?|admissions?|courses?|programs?|undergraduate|graduate|research-areas?|people|staff|sitemap|faqs?|register|landing-pages?|undergraduate-studies|graduate-studies|code-of-ethics|leadership|our-leadership|honors-program|honours-program|prospective-majors|change-of-major|change-major|change-major-procedures|academic-programs|degree-programs)(?:\/|$)/i;
const ACCOUNT_OR_SUBSCRIPTION_UTILITY_PATH_RE =
  /(?:^|\/)(?:account|myaccount|subscriptions?|subscribe|signin|sign-in|signup|sign-up|login|logout|order-support|opt-out|unsubscribe)(?:\/|\.(?:html?)?$|$)|[\/-](?:opt-out|unsubscribe)\.html?$/i;
const SUBSCRIPTION_CONFIRMATION_TITLE_RE =
  /^(?:you['’]re all set|subscription confirmed|confirm(?:ed)? your subscription|thanks for subscribing)[.!\s]*$/i;
const DATE_ARCHIVE_INDEX_PATH_RE = /^\/\d{4}(?:\/\d{2}){0,2}$/i;
const CURATED_ARCHIVE_INDEX_PATH_RE = /^\/(?:top|popular|best)(?:-posts|-articles)?$/i;
const ACADEMIC_RESEARCH_AREA_PATH_RE = /(?:^|\/)research\/[a-z0-9-]+$/i;
const ACADEMIC_WORK_URL_PATH_RE = /(?:^|\/)(?:article|doi|stable|pii)\/[^/]+/i;
const ACADEMIC_PAPER_SEGMENT_RE = /(?:^|\/)(?:article|articles|doi|papers?|stable|pii)(?:\/|$)/i;
const BARE_SECTION_INDEX_PATH_RE =
  /^\/(?:issues|articles|essays|posts|books|newsletters|podcasts|audio|videos|research|news|opinion|features|magazine|archive|archives|writing|blog|reviews|fiction|poetry|culture|politics|science|business|world|sport|lifestyle)\/?$/i;
const CHROME_SUBDOMAIN_RE =
  /^(?:support|help|helpdesk|shop|store|subscribe|subscriptions|account|myaccount|login|auth|careers|jobs|donate|press|events|admissions|checkout|cart|orders)\./i;
const HELPDESK_SAAS_SUFFIXES = [
  "zendesk.com",
  "freshdesk.com",
  "helpscoutdocs.com",
] as const;
const CONTRIBUTOR_DIRECTORY_TITLE_RE = /\|\s*contributors?\b|\bcontributors?\s+index\b/i;
const ARCHIVE_PAGINATION_RE =
  /(?:[?&](?:page|p|paged|offset|cursor|after|start)=[^&#]+|\/page\/\d+(?:\/|$)|\/p\/\d+(?:\/|$)|\/archive\/?|\/writing\/?|\/essays\/?|\/articles\/?|\/posts\/?)/i;
const STRICT_PAGINATION_URL_RE =
  /(?:[?&](?:page|p|paged|offset|cursor|after|start)=[^&#]+|\/page\/\d+(?:\/|$)|\/p\/\d+(?:\/|$))/i;
const PAGINATION_LABEL_RE =
  /^(?:next(?:\s+page)?|older(?:\s+(?:posts?|articles?|entries|stories))?|more(?:\s+(?:posts?|articles?|stories))?|load\s+more|see\s+more|show\s+more|page\s+\d+|\d+|»|›|→|next\s*»|older\s*→)$/i;
const STATIC_ASSET_EXT_RE =
  /\.(?:jpg|jpeg|png|gif|webp|avif|svg|ico|pdf|docx|doc|pptx|ppt|xlsx|xls|rtf|odt|epub|zip|gz|tar|css|js|mjs|woff2?|ttf|eot|xml|json)$/i;
const RETAIL_SEARCH_PATH_RE = /(?:^|\/)s$/i;
const RETAIL_PRODUCT_CATALOG_PATH_RE =
  /(?:^|\/)(?:dp|gp\/product|gp\/aw\/d|exec\/obidos\/asin|stores\/author)(?:\/|$)/i;
const RETAIL_AUTHOR_ASIN_PATH_RE = /(?:^|\/)e\/B[0-9][0-9A-Z]{8}(?:\/|$)/;
const BOOK_METADATA_CATALOG_PATH_RE = /(?:^|\/)(?:book\/show|work\/editions|works\/editions)(?:\/|$)/i;
const BOOK_EDITORIAL_CONTINUATION_SEGMENTS = new Set([
  "article",
  "backmatter",
  "chapter",
  "chapter-abstract",
  "division",
  "frontmatter",
  "section",
]);
const EVENT_NOTICE_TITLE_RE = /^(?:book talk|author talk|author event|book signing|webinar)\b|\b(?:book talk|author event|book signing)\s*[:\-–—]/i;
const GENERIC_INFO_OR_EDITIONS_TITLE_RE = /^(?:more info|\d+\s+editions?)(?:\s*[|—–-]\s*.*)?$/i;
const DOCUMENT_LIKE_PATH_RE = /(?:^|\/)(?:cv|curriculum-vitae|resume)(?:\/|$)/i;
const UNCONDITIONAL_CV_TITLE_RE =
  /(?:\bcurriculum\s+vitae\b|\b(?:see|view|download)\s+.+\bcv\b)/i;
const CV_OR_BOOKSTORE_TITLE_RE = /(?:\bcv\s*(?:\([^)]*\))?$|:\s*books?\s*$)/i;
const AUDIO_EXT_RE = /\.(?:mp3|m4a|ogg|wav|aac)(?:[?#]|$)/i;
const AUDIO_OR_PODCAST_PATH_RE = /(?:^|\/)(?:podcasts?|episodes?|audio)\/[^/]+/i;
const PODCAST_SLUG_SUFFIX_RE = /-podcast\/?$/i;
const PODCAST_TITLE_SUFFIX_RE = /[-–—|]\s*podcast\s*$/i;
const FEED_URL_HINT_RE =
  /(?:\/(?:rss|feed|atom|index\.xml|rss\.xml|feed\.xml|atom\.xml|feed\.json)(?:\/|$)|\.(?:rss|atom)(?:$|[?#]))/i;
const AVATAR_URL_HINT_RE = /(?:avatar|portrait|headshot|profile|author|bio[-_]?pic|mugshot)/i;
const LOGO_OR_ICON_URL_RE = /(?:logo|favicon|apple-touch-icon|brand[-_]?card|default[-_]?og|sprite|placeholder|\.svg(?:$|[?#]))/i;
const BOILERPLATE_TEXT_RE =
  /^(?:skip to|accept cookies|we use cookies|sign up(?:\s+for)?|subscribe\b(?:\s+(?:now|today|to))?|already a subscriber|log\s*in|sign\s*in|share on|follow us|copyright\s*©|all rights reserved|manage\s+(?:cookies|preferences|subscription)|your\s+privacy\s+choices)/i;
const CHROME_TITLE_PATTERNS: readonly RegExp[] = [
  /^(?:browse|explore|view|see|shop)\s+(?:all\s+)?(?:issues?|books?|genres?|imprints?|topics?|categories|collections?|catalog|archives?|articles?|reading\s+lists?|programs?|courses?|departments?)$/i,
  /^(?:view|see|browse)\s+all(?:\s+[^?!]{1,60})?$/i,
  /^(?:accessibility|privacy|cookie|editorial|diversity|inclusion|nondiscrimination)\s+(?:statement|policy|notice|guidelines)$/i,
  /^(?:(?:ecommerce|e-commerce|online|customer|reader|subscriber|member|technical|billing|account)\s+)?(?:order\s+)?(?:support|help|help\s+center|faqs?|service|portal)$/i,
  /^(?:press|media|publicity|rights|permissions|sales|advertising|marketing|academic|faculty|student|alumni|research)\s*(?:&|and|\/)\s*(?:publicity|media|press|permissions|rights|inquiries|events|resources|services|support)$/i,
  /^contact\s+(?:us|me|our\s+\w+|the\s+(?:editors?|newsroom|team|press)|support|press|media|editorial|sales|publicity|permissions|customer\s+(?:service|support)|[a-z0-9]{2,6})$/i,
  /^\d{1,3}\s+years?\s+of\s+(?:the\s+)?[a-z0-9&.\-]{2,16}$/i,
  /^(?:research|program|department|faculty|course|degree|academic|curriculum|graduate|undergraduate)\s+(?:overview|directory|areas?|programs?|courses?|requirements?|handbook|resources?|guide)$/i,
  /^code\s+of\s+(?:ethics|conduct)$/i,
  /^(?:our\s+)?leadership(?:\s+team)?$/i,
  /^author\s+events?$/i,
  /^(?:honors|honours)\s+program(?:\s+(?:overview|requirements?|application|guidelines|handbook))?$/i,
  /^prospective\s+(?:majors?|minors?|students?|undergraduates?|graduates?)$/i,
  /^change\s+(?:of\s+)?major(?:\s+(?:procedures?|process|form|requirements?|guidelines?|policy|info|information))?$/i,
  /^(?:undergraduate|graduate)\s+(?:studies|research)(?:\s+(?:overview|opportunities|program|programs|requirements?|handbook|guide|resources?|advising|courses?|information|procedures?))?$/i,
  /^(?:opinion|news|world|sport|sports|culture|business|politics|lifestyle|science|tech|technology|editorial|latest|all|featured)\s+videos?$/i,
];

// Protocol / platform adapters sanctioned by AGENTS.md D9 §3 (ZERO editorial newspapers/magazines)
const PODCAST_PLATFORM_HOSTS = new Set<string>([
  "podcasts.apple.com",
  "overcast.fm",
  "pca.st",
  "pocketcasts.com",
  "play.pocketcasts.com",
  "transistor.fm",
  "buzzsprout.com",
  "simplecast.com",
  "megaphone.fm",
  "omny.fm",
  "acast.com",
  "shows.acast.com",
  "podbean.com",
  "libsyn.com",
  "pod.link",
  "podcasts.google.com",
  "castro.fm",
  "podchaser.com",
  "listennotes.com",
  "anchor.fm",
]);

const NEWSLETTER_PLATFORM_SUFFIXES = [
  ".substack.com",
  ".beehiiv.com",
  ".ghost.io",
  ".buttondown.email",
  ".buttondown.com",
  ".paragraph.xyz",
  ".mirror.xyz",
];

const SOCIAL_SHARE_HOSTS_OR_PATHS_RE =
  /(?:twitter\.com\/intent\/|x\.com\/intent\/|twitter\.com\/share|facebook\.com\/sharer|linkedin\.com\/sharearticle|reddit\.com\/submit|wa\.me\/|t\.me\/share|mailto:|tel:)/i;

const NON_ARTICLE_TITLES = new Set<string>([
  "about",
  "about me",
  "about the author",
  "about this site",
  "about us",
  "accessibility",
  "accessibility statement",
  "admissions",
  "advertise",
  "advertise with us",
  "all",
  "all articles",
  "all issues",
  "all posts",
  "archive",
  "archives",
  "articles",
  "author events",
  "back",
  "back to top",
  "blog",
  "books",
  "browse",
  "browse all",
  "browse all issues",
  "buy now",
  "careers",
  "catalog",
  "categories",
  "change of major",
  "change of major procedures",
  "click here",
  "code of ethics",
  "collections",
  "contact",
  "contact me",
  "contact us",
  "continue reading",
  "contributors",
  "cookie policy",
  "cookie settings",
  "cookies",
  "courses",
  "departments",
  "donate",
  "editorial policy",
  "essays",
  "events",
  "faculty",
  "faculty directory",
  "faq",
  "faqs",
  "feed",
  "follow",
  "genres",
  "graduate",
  "graduate program",
  "graduate research",
  "graduate studies",
  "help",
  "home",
  "honors program",
  "honours program",
  "imprints",
  "issues",
  "jobs",
  "latest",
  "leadership",
  "learn more",
  "load more",
  "log in",
  "login",
  "manage subscription",
  "masthead",
  "media kit",
  "membership",
  "menu",
  "more",
  "my account",
  "newsletter",
  "newsletters",
  "next",
  "next page",
  "older",
  "older posts",
  "opinion videos",
  "order now",
  "order support",
  "our leadership",
  "our team",
  "people",
  "permissions",
  "podcast",
  "podcasts",
  "posts",
  "press",
  "press & publicity",
  "press and publicity",
  "previous",
  "previous page",
  "privacy",
  "privacy policy",
  "programs",
  "prospective majors",
  "read more",
  "reading list",
  "reading lists",
  "register",
  "research",
  "research areas",
  "research overview",
  "rights",
  "rights & permissions",
  "rights and permissions",
  "rss",
  "search",
  "see all",
  "see more",
  "share",
  "shop",
  "sign in",
  "sign up",
  "sitemap",
  "skip to content",
  "speaking",
  "staff",
  "staff directory",
  "store",
  "submissions",
  "subscribe",
  "subscribe now",
  "subscription",
  "subscriptions",
  "support",
  "terms",
  "terms & conditions",
  "terms and conditions",
  "terms of service",
  "terms of use",
  "topics",
  "undergraduate",
  "undergraduate program",
  "undergraduate research",
  "undergraduate research opportunities",
  "undergraduate studies",
  "undergraduate studies overview",
  "videos",
  "view all",
  "work with us",
  "writing",
]);

const MONTH_NAME_MAP: Record<string, string> = {
  jan: "01",
  january: "01",
  feb: "02",
  february: "02",
  mar: "03",
  march: "03",
  apr: "04",
  april: "04",
  may: "05",
  jun: "06",
  june: "06",
  jul: "07",
  july: "07",
  aug: "08",
  august: "08",
  sep: "09",
  sept: "09",
  september: "09",
  oct: "10",
  october: "10",
  nov: "11",
  november: "11",
  dec: "12",
  december: "12",
};

function escapeRegExp(raw: string): string {
  return raw.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function isBookReviewAboutAuthor(title: string, authorName: string): boolean {
  const cleanTitle = title.trim();
  const cleanAuthor = authorName.trim();
  if (!cleanTitle || !cleanAuthor || cleanAuthor.length < 3) return false;
  const escaped = escapeRegExp(cleanAuthor);
  const byReviewRe = new RegExp(`\\bby\\s+${escaped}\\b[^\\n]{0,28}\\breview\\b`, "i");
  const reviewByRe = new RegExp(`\\breview\\b[^\\n]{0,40}\\bby\\s+${escaped}\\b`, "i");
  return byReviewRe.test(cleanTitle) || reviewByRe.test(cleanTitle);
}

const INSTITUTIONAL_AWARD_NEWS_TITLE_RE =
  /^(?:(?:[a-z0-9][a-z0-9\s,'"“”&:-]{0,80})\s+)?(?:winner|winners|wins|won|receives?|received|awarded|named|selected|honou?red)\s+(?:of|for|as|with|the)?\s*.{0,120}\b(?:award|prize|honou?r|fellowship|medal)\b|^(?:award|prize|honou?r|fellowship|medal)\s+(?:winner|winners|announcement|recipient|recipients)\b/i;

function isInstitutionalAwardNewsTitle(title: string, rawUrl: string): boolean {
  const clean = title.trim();
  if (clean.length < 8 || !INSTITUTIONAL_AWARD_NEWS_TITLE_RE.test(clean)) return false;
  // First-person essays can legitimately use award language in the title ("How I Won...").
  if (/\b(?:i|me|my|we|our)\b/i.test(clean)) return false;
  try {
    const pathname = new URL(rawUrl).pathname;
    return /(?:^|\/)(?:news|press|press-releases?|announcements?)(?:\/|$)/i.test(pathname);
  } catch {
    return false;
  }
}

function isMentionBriefingAboutAuthor(title: string, authorName: string): boolean {
  const cleanTitle = title.trim();
  const cleanAuthor = authorName.trim();
  if (!cleanTitle || !cleanAuthor || cleanAuthor.length < 3) return false;
  const escaped = escapeRegExp(cleanAuthor);
  const mentionRe = new RegExp(
    `\\b(?:mentioning|quoting|citing|about)\\s+${escaped}\\b`,
    "i"
  );
  return mentionRe.test(cleanTitle);
}

/**
 * Resolves Firecrawl Cloud v2 transport with strict BYOK-first priority:
 *   1. Cloudflare AI Gateway Custom Provider BYOK when BOTH `CF_AIG_TOKEN` and
 *      `CF_AIG_FIRECRAWL_PROVIDER` are set — routes to `/v2` and omits `Authorization`
 *      header so AI Gateway injects the stored BYOK Firecrawl key automatically.
 *   2. Direct Firecrawl Cloud (`https://api.firecrawl.dev/v2`) when `FIRECRAWL_API_KEY` is set.
 *   3. Unconfigured (fail-closed, zero outbound calls).
 */
export function resolveFirecrawlTransport(env?: FirecrawlEnv): FirecrawlResolvedTransport {
  const aigToken = (env?.CF_AIG_TOKEN || "").trim();
  const providerSlug = (env?.CF_AIG_FIRECRAWL_PROVIDER || "")
    .trim()
    .replace(/^\/+|\/+$/g, "");

  if (aigToken && providerSlug) {
    const accountId = (
      env?.CF_ACCOUNT_ID ||
      env?.CF_AI_GATEWAY_ACCOUNT_ID ||
      DEFAULT_CF_AIG_ACCOUNT_ID
    ).trim();
    const gatewayId = (
      env?.CF_AIG_GATEWAY_ID ||
      env?.CF_AI_GATEWAY_ID ||
      DEFAULT_CF_AIG_GATEWAY_ID
    ).trim();
    const byokAlias = (env?.CF_AIG_BYOK_ALIAS || "").trim();
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      Accept: "application/json",
      "cf-aig-authorization": `Bearer ${aigToken}`,
    };
    if (byokAlias) {
      headers["cf-aig-byok-alias"] = byokAlias;
    }
    return {
      mode: "cf_ai_gateway_byok",
      baseUrl: `https://gateway.ai.cloudflare.com/v1/${accountId}/${gatewayId}/${providerSlug}/v2`,
      headers,
      providerSlug,
    };
  }

  const directKey = (env?.FIRECRAWL_API_KEY || "").trim();
  if (directKey) {
    return {
      mode: "direct",
      baseUrl: FIRECRAWL_CLOUD_BASE_URL,
      headers: {
        Authorization: `Bearer ${directKey}`,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
    };
  }

  return {
    mode: "unconfigured",
    baseUrl: "",
    headers: {},
  };
}

export function isFirecrawlConfigured(env?: FirecrawlEnv): boolean {
  return resolveFirecrawlTransport(env).mode !== "unconfigured";
}

/**
 * Cost-saving Layer 2 trigger gate:
 *   - Returns `false` (0 Firecrawl credits!) when Layer 1 (RSSHub / Native RSS / free podcasts /
 *     R2 catalog) ALREADY returned an avatar AND >= FIRECRAWL_TRIGGER_MIN_ARTICLES (20) works.
 *   - Returns `true` ONLY when Layer 1 returned < 20 textual works OR no avatar, triggering Firecrawl v2
 *     to backfill up to TARGET_INITIAL_ARTICLES (20+) cross-platform works.
 */
export function shouldTriggerFirecrawlFallback(input: {
  avatarUrl?: string | null;
  articlesCount: number;
}): boolean {
  const hasAvatar = Boolean((input.avatarUrl || "").trim());
  return !hasAvatar || input.articlesCount < FIRECRAWL_TRIGGER_MIN_ARTICLES;
}

function sanitizeHttpUrl(raw: unknown, baseUrl?: string): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || /^(?:data|javascript|vbscript):/i.test(trimmed)) return null;
  try {
    const parsed = baseUrl ? new URL(trimmed, baseUrl) : new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.hash = "";
    return parsed.toString();
  } catch {
    return null;
  }
}

/**
 * Canonicalizes a URL for deduplication ledgers (`fetchedPageUrls` & `existingArticleUrls`):
 * normalizes scheme/host (strips `www.`), removes fragment and tracking query params,
 * sorts remaining query parameters (preserving pagination keys like `?page=2`), and trims trailing slash.
 */
export function canonicalizeFirecrawlUrl(raw: unknown, baseUrl?: string): string | null {
  const clean = sanitizeHttpUrl(raw, baseUrl);
  if (!clean) return null;
  try {
    const parsed = new URL(clean);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
    const path = parsed.pathname.replace(/\/+$/, "") || "/";
    const keptParams: Array<[string, string]> = [];
    for (const [k, v] of parsed.searchParams.entries()) {
      const lowerKey = k.toLowerCase();
      if (shouldStripArticleQueryParam(lowerKey, parsed.hostname) || lowerKey === "seq" || lowerKey === "redirectedfrom") continue;
      keptParams.push([k, v]);
    }
    keptParams.sort((a, b) => (a[0] === b[0] ? a[1].localeCompare(b[1]) : a[0].localeCompare(b[0])));
    const qs = keptParams.length > 0 ? `?${new URLSearchParams(keptParams).toString()}` : "";
    return `https://${host}${path === "/" && !qs ? "" : path}${qs}`;
  } catch {
    return null;
  }
}

function buildCanonicalUrlSet(urls?: Iterable<string>): Set<string> {
  const out = new Set<string>();
  if (!urls) return out;
  for (const raw of urls) {
    const canon = canonicalizeFirecrawlUrl(raw);
    if (canon) out.add(canon);
  }
  return out;
}

function isUrlInCanonicalSet(url: string, ledger: Set<string>): boolean {
  const canon = canonicalizeFirecrawlUrl(url);
  return canon !== null && ledger.has(canon);
}

function sanitizeText(raw: unknown, maxLen: number): string | null {
  if (typeof raw !== "string") return null;
  const cleaned = raw.replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  return cleaned.length > maxLen ? `${cleaned.slice(0, maxLen - 3).trimEnd()}...` : cleaned;
}

function normalizeIsoDate(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const ts = Date.parse(trimmed);
  return Number.isFinite(ts) ? new Date(ts).toISOString() : null;
}

function extractDomainFromUrl(rawUrl: string): string | null {
  try {
    return new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return null;
  }
}

const TRACKING_OR_ICON_URL_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|favicon|apple-touch-icon|site-icon|mstile|mask-icon|-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:\?.*)?$|\.(?:ico|svg)(?:[?#].*)?$)/i;

const AVATAR_LOGO_URL_RE =
  /(?:\/(?:logos?|favicons?|icons?|brand-assets?|sprites?)\/|(?:^|\/)(?:[a-z0-9_-]*[-_.])?(?:logo|wordmark|favicon|site-icon|brand-mark|default-avatar|placeholder)(?:[-_.][a-z0-9@]+)*\.[a-z0-9]{2,5}(?:[?#].*)?$)/i;

function sanitizeEditorialImageUrl(
  raw: unknown,
  baseUrl?: string,
  strictAvatar = false
): string | null {
  const url = sanitizeHttpUrl(raw, baseUrl);
  if (!url) return null;
  if (TRACKING_OR_ICON_URL_RE.test(url)) return null;
  if (strictAvatar && AVATAR_LOGO_URL_RE.test(url)) return null;
  return url;
}

/**
 * Classifies a work's content kind strictly from protocol/platform URL signals and metadata
 * (ZERO hardcoded editorial publication whitelists).
 */
export function classifyFirecrawlContentKind(
  url: string,
  title?: string | null,
  _summary?: string | null,
  audioUrl?: string | null
): FirecrawlContentKind {
  const host = extractDomainFromUrl(url) || "";
  let pathname = "";
  try {
    pathname = new URL(url).pathname.toLowerCase();
  } catch {
    pathname = "";
  }

  if (audioUrl && audioUrl.trim()) return "podcast";
  if (AUDIO_EXT_RE.test(url)) return "podcast";
  if (PODCAST_PLATFORM_HOSTS.has(host)) return "podcast";
  if (host === "open.spotify.com" && (pathname.startsWith("/episode/") || pathname.startsWith("/show/"))) {
    return "podcast";
  }
  if (AUDIO_OR_PODCAST_PATH_RE.test(pathname) || PODCAST_SLUG_SUFFIX_RE.test(pathname)) {
    return "podcast";
  }

  if (
    host === "youtube.com" ||
    host === "m.youtube.com" ||
    host === "youtu.be" ||
    (host === "vimeo.com" && /^\/\d+/.test(pathname)) ||
    /\/videos?\/[^/]+/i.test(pathname)
  ) {
    return "video";
  }

  if (
    (host === "x.com" || host === "twitter.com") &&
    /^\/[^/]+\/(?:status|article)\//i.test(pathname)
  ) {
    return "x_article";
  }

  if (title && PODCAST_TITLE_SUFFIX_RE.test(title.trim())) {
    return "podcast";
  }

  if (
    NEWSLETTER_PLATFORM_SUFFIXES.some((suffix) => host.endsWith(suffix)) ||
    /\/(?:newsletters?|issues?)\/[^/]+/i.test(pathname)
  ) {
    return "newsletter";
  }

  // Episode wording is strong evidence only in the title. Summaries often mention an
  // adjacent podcast episode while linking an ordinary written essay.
  if (/\b(?:podcast\s+episode|episode\s+#?\d+|ep\.\s*\d+)\b/i.test(title || "")) {
    return "podcast";
  }

  try {
    if (isPublisherBookProductUrl(new URL(url))) return "book";
  } catch {
    // malformed URLs are rejected by the caller's work-item hygiene checks
  }

  return "article";
}

function extractDateFromUrlOrText(url: string, text: string): string | null {
  // 1. Numeric date in URL: /2026/11/24/ or /2026/11/ or /2026-11-24
  const numUrlMatch = /\/(20\d{2})\/(0[1-9]|1[0-2])(?:\/(0[1-9]|[12]\d|3[01]))?(?:\/|$|-)/.exec(url);
  if (numUrlMatch) {
    const [, y, m, d] = numUrlMatch;
    return `${y}-${m}-${d || "01"}T00:00:00.000Z`;
  }
  const isoUrlMatch = /\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b/.exec(url);
  if (isoUrlMatch) {
    const [, y, m, d] = isoUrlMatch;
    return `${y}-${m}-${d}T00:00:00.000Z`;
  }
  // 2. Named month in URL: /2026/nov/24/
  const namedUrlMatch =
    /\/(20\d{2})\/(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)(?:\/(0?[1-9]|[12]\d|3[01]))?(?:\/|$)/i.exec(
      url
    );
  if (namedUrlMatch) {
    const [, y, mon, d] = namedUrlMatch;
    const mm = MONTH_NAME_MAP[mon.toLowerCase()];
    if (mm) {
      const dd = d ? d.padStart(2, "0") : "01";
      return `${y}-${mm}-${dd}T00:00:00.000Z`;
    }
  }

  // 3. ISO date in surrounding text
  const isoTextMatch = /\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b/.exec(text);
  if (isoTextMatch) {
    const [, y, m, d] = isoTextMatch;
    return `${y}-${m}-${d}T00:00:00.000Z`;
  }

  // 4. Month DD, YYYY (e.g. Nov 24, 2026 or November 24 2026)
  const mdyMatch =
    /\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?,?\s+(20\d{2})\b/i.exec(
      text
    );
  if (mdyMatch) {
    const mm = MONTH_NAME_MAP[mdyMatch[1].toLowerCase()];
    if (mm) {
      return `${mdyMatch[3]}-${mm}-${mdyMatch[2].padStart(2, "0")}T00:00:00.000Z`;
    }
  }

  // 5. DD Month YYYY (e.g. 24 Nov 2026)
  const dmyMatch =
    /\b(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?\s+(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?,?\s+(20\d{2})\b/i.exec(
      text
    );
  if (dmyMatch) {
    const mm = MONTH_NAME_MAP[dmyMatch[2].toLowerCase()];
    if (mm) {
      return `${dmyMatch[3]}-${mm}-${dmyMatch[1].padStart(2, "0")}T00:00:00.000Z`;
    }
  }

  // 6. Month YYYY (e.g. October 2026)
  const myMatch =
    /\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(20\d{2})\b/i.exec(
      text
    );
  if (myMatch) {
    const mm = MONTH_NAME_MAP[myMatch[1].toLowerCase()];
    if (mm) {
      return `${myMatch[2]}-${mm}-01T00:00:00.000Z`;
    }
  }

  return null;
}

function isDateOnlyLine(line: string): boolean {
  const trimmed = line.replace(/^[•·|—–-]+\s*|\s*[•·|—–-]+$/g, "").trim();
  if (!trimmed || trimmed.length > 48) return false;
  if (/^(?:published|updated|posted)\s*:?\s*/i.test(trimmed)) {
    return extractDateFromUrlOrText("", trimmed) !== null;
  }
  const stripped = trimmed
    .replace(
      /\b(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\b/gi,
      ""
    )
    .replace(/\b\d{1,4}(?:st|nd|rd|th)?\b/gi, "")
    .replace(/[\s,./:-]+/g, "");
  return stripped.length === 0 && /\d{4}/.test(trimmed);
}

interface ScannedMarkdownToken {
  kind: "image" | "link";
  rawLabel: string;
  rawHref: string;
  embeddedImageUrl: string | null;
  start: number;
  end: number;
}

function parseHrefDestination(rawInner: string): string {
  const trimmed = rawInner.trim();
  if (!trimmed) return "";
  if (trimmed.startsWith("<")) {
    const endAngle = trimmed.indexOf(">");
    if (endAngle > 1) return trimmed.slice(1, endAngle).trim();
  }
  // Strip optional markdown title ("..." or '...') after whitespace
  const spaceIdx = trimmed.search(/\s+["'(]/);
  return (spaceIdx > 0 ? trimmed.slice(0, spaceIdx) : trimmed).trim();
}

function extractFirstEmbeddedMarkdownImage(rawLabel: string): string | null {
  const idx = rawLabel.indexOf("![");
  if (idx < 0) return null;
  const closeBracket = rawLabel.indexOf("]", idx + 2);
  if (closeBracket < 0 || rawLabel[closeBracket + 1] !== "(") return null;
  let parenDepth = 1;
  let pos = closeBracket + 2;
  const maxPos = Math.min(rawLabel.length, pos + 600);
  while (pos < maxPos && parenDepth > 0) {
    const ch = rawLabel[pos];
    if (ch === "(") parenDepth += 1;
    else if (ch === ")") parenDepth -= 1;
    pos += 1;
  }
  if (parenDepth !== 0) return null;
  return parseHrefDestination(rawLabel.slice(closeBracket + 2, pos - 1));
}

function stripEmbeddedMarkdownImages(rawLabel: string): string {
  let out = "";
  let i = 0;
  while (i < rawLabel.length) {
    if (rawLabel[i] === "!" && rawLabel[i + 1] === "[") {
      const closeBracket = rawLabel.indexOf("]", i + 2);
      if (closeBracket >= 0 && rawLabel[closeBracket + 1] === "(") {
        let parenDepth = 1;
        let pos = closeBracket + 2;
        const maxPos = Math.min(rawLabel.length, pos + 600);
        while (pos < maxPos && parenDepth > 0) {
          const ch = rawLabel[pos];
          if (ch === "(") parenDepth += 1;
          else if (ch === ")") parenDepth -= 1;
          pos += 1;
        }
        if (parenDepth === 0) {
          i = pos;
          continue;
        }
      }
    }
    out += rawLabel[i];
    i += 1;
  }
  return out;
}

/**
 * Linear-time balanced Markdown link & image scanner (zero regex backtracking).
 * Supports multi-line card links and nested `[![alt](img)](url)` blocks emitted by Firecrawl v2.
 */
function scanMarkdownTokens(markdown: string): ScannedMarkdownToken[] {
  const tokens: ScannedMarkdownToken[] = [];
  const len = markdown.length;
  let i = 0;

  while (i < len) {
    const isImage = markdown[i] === "!" && markdown[i + 1] === "[";
    const isLink = !isImage && markdown[i] === "[" && (i === 0 || markdown[i - 1] !== "\\");
    if (!isImage && !isLink) {
      i += 1;
      continue;
    }

    const labelStart = isImage ? i + 2 : i + 1;
    let depth = 1;
    let pos = labelStart;
    const maxLabelEnd = Math.min(len, labelStart + 1600);
    while (pos < maxLabelEnd && depth > 0) {
      const ch = markdown[pos];
      if (ch === "\\") {
        pos += 2;
        continue;
      }
      if (ch === "[") depth += 1;
      else if (ch === "]") depth -= 1;
      pos += 1;
    }

    if (depth !== 0) {
      i += 1;
      continue;
    }

    const closeBracket = pos - 1;
    if (markdown[closeBracket + 1] !== "(") {
      i += 1;
      continue;
    }

    let parenDepth = 1;
    let hrefPos = closeBracket + 2;
    const maxHrefEnd = Math.min(len, hrefPos + 600);
    while (hrefPos < maxHrefEnd && parenDepth > 0) {
      const ch = markdown[hrefPos];
      if (ch === "\n" || ch === "\r") break;
      if (ch === "(") parenDepth += 1;
      else if (ch === ")") parenDepth -= 1;
      hrefPos += 1;
    }

    if (parenDepth !== 0) {
      i += 1;
      continue;
    }

    const rawLabel = markdown.slice(labelStart, closeBracket);
    const rawHref = parseHrefDestination(markdown.slice(closeBracket + 2, hrefPos - 1));
    const embeddedImageUrl = isLink ? extractFirstEmbeddedMarkdownImage(rawLabel) : null;

    tokens.push({
      kind: isImage ? "image" : "link",
      rawLabel,
      rawHref,
      embeddedImageUrl,
      start: i,
      end: hrefPos,
    });
    i = hrefPos;
  }

  return tokens;
}

function cleanMarkdownInlineText(raw: string): string {
  return raw
    .replace(/\\([\\`*_{}[\]()#+\-.!|])/g, "$1")
    .replace(/^#{1,6}\s+/, "")
    .replace(/[*_`~]+/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function extractPageNumberFromUrl(url: string): number | null {
  try {
    const parsed = new URL(url);
    for (const key of ["page", "p", "paged"]) {
      const val = parsed.searchParams.get(key);
      if (val && /^\d+$/.test(val)) {
        return Number.parseInt(val, 10);
      }
    }
    const pathMatch = /\/(?:page|p)\/(\d+)(?:\/|$)/i.exec(parsed.pathname);
    if (pathMatch) {
      return Number.parseInt(pathMatch[1], 10);
    }
  } catch {
    // ignore
  }
  return null;
}

function isPaginationCandidateUrl(
  candidateUrl: string,
  pageUrl: string,
  label: string,
  isPersonalSite: boolean
): boolean {
  const pageHost = extractDomainFromUrl(pageUrl);
  const candHost = extractDomainFromUrl(candidateUrl);
  if (!pageHost || !candHost || candHost !== pageHost) return false;

  const canonPage = canonicalizeFirecrawlUrl(pageUrl);
  const canonCand = canonicalizeFirecrawlUrl(candidateUrl);
  if (!canonPage || !canonCand || canonCand === canonPage) return false;

  let pagePath = "/";
  let candPath = "/";
  try {
    pagePath = new URL(pageUrl).pathname.replace(/\/+$/, "").toLowerCase() || "/";
    candPath = new URL(candidateUrl).pathname.replace(/\/+$/, "").toLowerCase() || "/";
  } catch {
    return false;
  }

  const pageNum = extractPageNumberFromUrl(candidateUrl);
  if (pageNum !== null && pageNum <= 1) return false;

  const isUnderSameArchivePrefix =
    pagePath === "/"
      ? isPersonalSite || /^\/(?:page\/\d+|p\/\d+|archive|writing|essays|articles|posts)/i.test(candPath) || STRICT_PAGINATION_URL_RE.test(candidateUrl)
      : candPath === pagePath || candPath.startsWith(`${pagePath}/`);

  if (STRICT_PAGINATION_URL_RE.test(candidateUrl) && isUnderSameArchivePrefix) {
    return true;
  }

  const cleanLabel = label.trim();
  if (cleanLabel && PAGINATION_LABEL_RE.test(cleanLabel) && isUnderSameArchivePrefix) {
    return true;
  }

  if (
    isPersonalSite &&
    pagePath === "/" &&
    /^\/(?:archive|writing|essays|articles|posts)$/i.test(candPath)
  ) {
    return true;
  }

  return false;
}

function isAuthorScopedFeedCandidate(
  candidateUrl: string,
  pageUrl: string,
  isPersonalSite: boolean
): boolean {
  if (!FEED_URL_HINT_RE.test(candidateUrl)) return false;
  const pageHost = extractDomainFromUrl(pageUrl);
  const candHost = extractDomainFromUrl(candidateUrl);
  if (!pageHost || !candHost || candHost !== pageHost) return false;

  try {
    const pagePath = new URL(pageUrl).pathname.replace(/\/+$/, "").toLowerCase();
    const candPath = new URL(candidateUrl).pathname.replace(/\/+$/, "").toLowerCase();
    if (isPersonalSite || !pagePath || pagePath === "/") {
      return true;
    }
    // On multi-author sites, strictly require the feed URL to live under the author's profile path
    return candPath.startsWith(`${pagePath}/`) || candPath === `${pagePath}.rss` || candPath === `${pagePath}.xml`;
  } catch {
    return false;
  }
}

function isSameAsExternalIdentityUrl(
  candidateUrl: string,
  pageHost: string | null,
  authorName?: string | null
): boolean {
  if (SOCIAL_SHARE_HOSTS_OR_PATHS_RE.test(candidateUrl)) return false;
  const candHost = extractDomainFromUrl(candidateUrl);
  if (!candHost || candHost === pageHost) return false;

  let pathname = "/";
  try {
    pathname = new URL(candidateUrl).pathname.replace(/\/+$/, "");
  } catch {
    return false;
  }
  const segs = pathname.split("/").filter(Boolean);

  if (candHost === "x.com" || candHost === "twitter.com") {
    if (segs.length !== 1) return false;
    const handle = segs[0].toLowerCase();
    if (["home", "explore", "search", "share", "intent", "i", "privacy", "tos", "login"].includes(handle)) {
      return false;
    }
    // Reject obvious publisher social handle matching pageHost stem on multi-author sites
    const pubStem = (pageHost || "").split(".")[0]?.replace(/[^a-z0-9]/g, "") || "";
    if (pubStem.length >= 4 && handle.replace(/[^a-z0-9]/g, "") === pubStem) {
      return false;
    }
    return true;
  }

  if (candHost === "github.com") {
    return segs.length === 1 && !["about", "pricing", "features", "login", "signup", "topics", "explore"].includes(segs[0].toLowerCase());
  }

  if (candHost === "linkedin.com") {
    return segs.length >= 2 && segs[0].toLowerCase() === "in";
  }

  if (candHost.endsWith(".wikipedia.org")) {
    return segs.length >= 2 && segs[0].toLowerCase() === "wiki";
  }

  if (candHost === "bsky.app") {
    return segs.length >= 2 && segs[0].toLowerCase() === "profile";
  }

  if (candHost === "threads.net" || candHost === "youtube.com") {
    return segs.length === 1 && segs[0].startsWith("@");
  }

  if (segs.length === 1 && segs[0].startsWith("@")) {
    // Mastodon / Fediverse profile
    return true;
  }

  if (NEWSLETTER_PLATFORM_SUFFIXES.some((s) => candHost.endsWith(s)) && segs.length === 0) {
    return true;
  }

  // Author personal website root matching author name tokens
  if (segs.length === 0 && authorName) {
    const authorCompact = authorName.toLowerCase().replace(/[^a-z0-9]/g, "");
    const hostStem = candHost.split(".")[0]?.replace(/[^a-z0-9]/g, "") || "";
    if (authorCompact.length >= 5 && hostStem.length >= 4 && (hostStem.includes(authorCompact) || authorCompact.includes(hostStem))) {
      return true;
    }
  }

  return false;
}

function isGoodAvatarCandidateUrl(imgUrl: string, alt: string, authorName?: string | null): boolean {
  if (LOGO_OR_ICON_URL_RE.test(imgUrl)) return false;
  if (AVATAR_URL_HINT_RE.test(imgUrl)) return true;
  const cleanAlt = alt.trim().toLowerCase();
  if (!cleanAlt) return false;
  if (/\b(?:avatar|portrait|headshot|photo of|picture of)\b/i.test(cleanAlt)) return true;
  if (authorName && authorName.trim().length >= 3) {
    return namesRoughlyMatch(authorName, cleanAlt);
  }
  return false;
}

function isChromeOrHelpdeskHost(rawHost: string): boolean {
  const host = rawHost.trim().toLowerCase().replace(/^www\./, "");
  if (!host) return false;
  if (CHROME_SUBDOMAIN_RE.test(host)) return true;
  return HELPDESK_SAAS_SUFFIXES.some((suffix) => host === suffix || host.endsWith(`.${suffix}`));
}

function isChromeOrBoilerplateTitle(
  title: string,
  options?: { url?: string; publishedAt?: string | null }
): boolean {
  const clean = title.trim();
  if (!clean) return true;
  const stripped = clean.replace(/[.!:;—–-]+$/g, "").trim();
  if (!stripped) return true;
  const lower = stripped.toLowerCase();
  if (NON_ARTICLE_TITLES.has(lower)) return true;
  if (GENERIC_INFO_OR_EDITIONS_TITLE_RE.test(stripped)) return true;
  if (PAGINATION_LABEL_RE.test(stripped)) return true;
  if (CONTRIBUTOR_DIRECTORY_TITLE_RE.test(stripped)) return true;
  if (BOILERPLATE_TEXT_RE.test(stripped)) return true;
  if (CHROME_TITLE_PATTERNS.some((re) => re.test(stripped))) return true;

  // Reject undated short corporate "About <org>" pages (<= 5 words when URL has no date segment)
  if (options && /^about\s+/i.test(stripped) && !/[?!]/.test(clean)) {
    const words = stripped.split(/\s+/).filter(Boolean);
    const hasDate =
      Boolean(options.publishedAt && options.publishedAt.trim()) ||
      Boolean(options.url && hasDatedArticleUrl(options.url));
    if (words.length >= 2 && words.length <= 5 && !hasDate) {
      return true;
    }
  }

  return false;
}

function isPureTaxonomyLabel(title: string): boolean {
  const clean = title.trim();
  if (!clean) return false;
  // Headlines with sentence punctuation are not bare taxonomy/category labels
  if (/[?!:—–"“”']/.test(clean)) return false;

  // Comma-separated short taxonomy list (e.g. "Mind, Body, Spirit", "Race, Ethnicity, Nation")
  if (clean.includes(",")) {
    const parts = clean
      .split(",")
      .map((p) => p.trim())
      .filter(Boolean);
    if (parts.length >= 2 && parts.length <= 4) {
      const allShortNounPhrases = parts.every((part) => {
        const words = part
          .replace(/^(?:and|&)\s+/i, "")
          .split(/\s+/)
          .filter(Boolean);
        return words.length >= 1 && words.length <= 2;
      });
      if (allShortNounPhrases) return true;
    }
  }

  // Short "X & Y" / "X and Y" / "X / Y" category pairs (e.g. "Biography & Memoir", "Gender and Sexuality")
  const pairParts = clean
    .split(/\s*(?:&|\/)\s*|\s+and\s+/i)
    .map((p) => p.trim())
    .filter(Boolean);
  if (pairParts.length >= 2 && pairParts.length <= 3) {
    const allShort = pairParts.every((part) => {
      const words = part.split(/\s+/).filter(Boolean);
      return words.length >= 1 && words.length <= 2;
    });
    if (allShort) return true;
  }

  return false;
}

function hasDescriptiveHeadline(title: string): boolean {
  const clean = title.trim();
  if (!clean || isPureTaxonomyLabel(clean)) return false;
  const cjkChars = clean.match(/[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]/g);
  if (cjkChars && cjkChars.length >= 8) return true;
  const realWords = clean
    .split(/\s+/)
    .map((w) => w.replace(/^[^a-zA-Z0-9\u4e00-\u9fff]+|[^a-zA-Z0-9\u4e00-\u9fff]+$/g, ""))
    .filter((w) => w.length > 0 && w !== "&");
  return realWords.length >= 4;
}

function hasDatedArticleUrl(url: string): boolean {
  try {
    const pathname = new URL(url).pathname.replace(/\/+$/, "");
    return (
      /\/(?:19|20)\d{2}(?:\/|$)/.test(pathname) ||
      /\b(?:19|20)\d{2}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])\b/.test(pathname)
    );
  } catch {
    return false;
  }
}

function isUndatedAcademicResearchAreaPath(
  cleanPath: string,
  rawUrl: string,
  publishedAt: string | null
): boolean {
  if (publishedAt) return false;
  if (!ACADEMIC_RESEARCH_AREA_PATH_RE.test(cleanPath)) return false;
  if (hasDatedArticleUrl(rawUrl) || /\/(?:19|20)\d{2}(?:\/|$|-)/.test(cleanPath)) return false;
  if (ACADEMIC_PAPER_SEGMENT_RE.test(cleanPath)) return false;
  return true;
}

function hasDatedOrDeepArticleSlug(url: string): boolean {
  if (hasDatedArticleUrl(url)) return true;
  try {
    const pathname = new URL(url).pathname.replace(/\/+$/, "");
    if (NON_ARTICLE_DIRECTORY_PATH_RE.test(pathname)) return false;
    if (ACADEMIC_WORK_URL_PATH_RE.test(pathname)) return true;
    const segs = pathname.split("/").filter(Boolean);
    const leaf = segs[segs.length - 1] || "";
    const cleanLeaf = leaf.replace(/\.[a-z0-9]{1,5}$/i, "");
    const hyphenWords = cleanLeaf
      .split(/[-_]+/)
      .filter((w) => w.length >= 2 && /[a-z0-9]/i.test(w));
    return hyphenWords.length >= 4;
  } catch {
    return false;
  }
}

function hasStaticAssetExtension(pathname: string): boolean {
  const trimmed = pathname.replace(/\/+$/, "").trim();
  if (!trimmed) return false;
  if (STATIC_ASSET_EXT_RE.test(trimmed)) return true;
  try {
    const decoded = decodeURIComponent(trimmed).replace(/\/+$/, "").trim();
    if (decoded && STATIC_ASSET_EXT_RE.test(decoded)) return true;
  } catch {
    // Malformed percent-encoding; raw pathname check already ran above
  }
  return false;
}

function isBookMetadataCatalogUrl(parsed: URL): boolean {
  const cleanPath = parsed.pathname.replace(/\/+$/, "");
  if (BOOK_METADATA_CATALOG_PATH_RE.test(cleanPath)) return true;
  const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
  // Scanned-item/object detail pages are bibliographic metadata or lending artifacts,
  // not editorial text written for reading as an article.
  if ((host === "archive.org" || host.endsWith(".archive.org")) && /^\/details\/[^/]+/i.test(cleanPath)) {
    return true;
  }
  return false;
}

function isPublisherBookProductUrl(parsed: URL): boolean {
  const segments = parsed.pathname.split("/").filter(Boolean);
  for (let index = 0; index < segments.length - 1; index += 1) {
    if (!/^books?$/i.test(segments[index])) continue;
    if (!/^\d{5,}$/.test(segments[index + 1])) continue;
    const remainder = segments.slice(index + 2);
    if (remainder.length === 0) return true;
    // Canonical publisher product pages usually have exactly one title slug after the numeric id.
    // Deeper paths are often book chapters/articles (OUP-style `/book/<id>/chapter/<id>`), so
    // fail conservative rather than excluding real textual works from the article target.
    if (remainder.length > 1) return false;
    return !BOOK_EDITORIAL_CONTINUATION_SEGMENTS.has(remainder[0].toLowerCase());
  }
  return false;
}

function isRetailOrBookstoreCatalogUrl(parsed: URL): boolean {
  const cleanPath = parsed.pathname.replace(/\/+$/, "");
  if (isBookMetadataCatalogUrl(parsed)) return true;
  if (RETAIL_SEARCH_PATH_RE.test(cleanPath)) {
    const sp = parsed.searchParams;
    if (sp.has("rh") || sp.has("k") || sp.has("field-keywords")) {
      return true;
    }
  }
  if (RETAIL_PRODUCT_CATALOG_PATH_RE.test(cleanPath)) {
    return true;
  }
  if (RETAIL_AUTHOR_ASIN_PATH_RE.test(cleanPath)) {
    return true;
  }
  return false;
}

function isCvOrBookstoreTitle(
  title: string,
  parsed: URL,
  publishedAt: string | null
): boolean {
  const clean = title.trim();
  if (!clean) return false;
  if (UNCONDITIONAL_CV_TITLE_RE.test(clean)) return true;
  if (!CV_OR_BOOKSTORE_TITLE_RE.test(clean)) return false;

  let decodedPath = parsed.pathname;
  try {
    decodedPath = decodeURIComponent(parsed.pathname);
  } catch {
    // Fallback to raw pathname
  }
  const isDocumentLike =
    hasStaticAssetExtension(parsed.pathname) || DOCUMENT_LIKE_PATH_RE.test(decodedPath);
  const isUndated = !publishedAt && !hasDatedArticleUrl(parsed.toString());
  return isUndated || isDocumentLike;
}

/**
 * Canonical signal-driven hygiene filter for author work items across scraping, search,
 * R2 read-through auto-healing, and cache merge (ZERO hardcoded publication domain lists).
 */
export function isCleanAuthorWorkItem(
  article: {
    title: string;
    url: string;
    published_at?: string | null;
    summary?: string | null;
    content_kind?: string | null;
    audio_url?: string | null;
  },
  options?: { authorName?: string | null; isPersonalSite?: boolean }
): boolean {
  const rawTitle = typeof article.title === "string" ? article.title.trim() : "";
  const rawUrl = typeof article.url === "string" ? article.url.trim() : "";
  if (!rawTitle || !rawUrl) return false;
  if (isExcludedAuthorWork(article.content_kind, rawUrl)) return false;
  if (SOCIAL_SHARE_HOSTS_OR_PATHS_RE.test(rawUrl)) return false;
  if (FEED_URL_HINT_RE.test(rawUrl)) return false;

  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
  } catch {
    return false;
  }

  if (isChromeOrHelpdeskHost(parsed.hostname)) return false;

  const cleanPath = parsed.pathname.replace(/\/+$/, "");
  const hasWordPressPostIdQuery = /[?&](?:p|post_id|page_id)=\d+(?:&|$)/i.test(parsed.search);
  const isWordPressPostPermalink = hasWordPressPostIdQuery && (!cleanPath || cleanPath === "/");
  if ((!cleanPath || cleanPath === "/") && !hasWordPressPostIdQuery) return false;
  if (hasStaticAssetExtension(parsed.pathname)) return false;
  if (isRetailOrBookstoreCatalogUrl(parsed)) return false;
  if (STRICT_PAGINATION_URL_RE.test(rawUrl) && !isWordPressPostPermalink) return false;

  // Account/subscription utility routes are never works, even when their path happens
  // to contain the word "podcast" (for example podcast subscription handoff URLs).
  // Keep this deliberately narrower than the generic directory regex: legitimate
  // podcast/video episodes can live under author directories and must remain eligible
  // for the media-kind exemptions below.
  if (ACCOUNT_OR_SUBSCRIPTION_UTILITY_PATH_RE.test(cleanPath)) return false;

  const cleanPublishedAt =
    typeof article.published_at === "string" && article.published_at.trim()
      ? article.published_at.trim()
      : null;
  const cleanSummary =
    typeof article.summary === "string" && article.summary.trim()
      ? article.summary.trim()
      : null;

  const inferredKind = classifyFirecrawlContentKind(
    rawUrl,
    rawTitle,
    cleanSummary,
    article.audio_url ?? null
  );
  const rawKind = (article.content_kind || "").trim().toLowerCase();
  const effectiveKind: FirecrawlContentKind =
    rawKind === "book" ||
    rawKind === "podcast" ||
    rawKind === "newsletter" ||
    rawKind === "x_article" ||
    rawKind === "video"
      ? rawKind
      : inferredKind;

  if (
    effectiveKind !== "podcast" &&
    effectiveKind !== "video" &&
    effectiveKind !== "x_article"
  ) {
    if (BARE_SECTION_INDEX_PATH_RE.test(cleanPath)) return false;
    if (DATE_ARCHIVE_INDEX_PATH_RE.test(cleanPath)) return false;
    if (CURATED_ARCHIVE_INDEX_PATH_RE.test(cleanPath)) return false;
    if (NON_ARTICLE_DIRECTORY_PATH_RE.test(cleanPath)) return false;
    if (isUndatedAcademicResearchAreaPath(cleanPath, rawUrl, cleanPublishedAt)) return false;
  }

  if (SUBSCRIPTION_CONFIRMATION_TITLE_RE.test(rawTitle)) return false;
  if (isChromeOrBoilerplateTitle(rawTitle, { url: rawUrl, publishedAt: cleanPublishedAt })) {
    return false;
  }
  if (isInstitutionalAwardNewsTitle(rawTitle, rawUrl)) return false;
  if (
    effectiveKind !== "book" &&
    effectiveKind !== "podcast" &&
    effectiveKind !== "video" &&
    effectiveKind !== "x_article" &&
    EVENT_NOTICE_TITLE_RE.test(rawTitle)
  ) {
    return false;
  }
  if (isCvOrBookstoreTitle(rawTitle, parsed, cleanPublishedAt)) return false;

  const authorName = options?.authorName?.trim() || "";
  if (authorName && isBookReviewAboutAuthor(rawTitle, authorName)) {
    return false;
  }

  const isPersonalSite = Boolean(options?.isPersonalSite);
  if (
    !isPersonalSite &&
    !hasGenuineMultiAuthorWorkSignal({
      title: rawTitle,
      url: rawUrl,
      publishedAt: cleanPublishedAt,
      summary: cleanSummary,
      contentKind: effectiveKind,
    })
  ) {
    return false;
  }

  return true;
}

function hasDatedOrExplicitWorkPath(url: string): boolean {
  if (hasDatedArticleUrl(url)) return true;
  try {
    const pathname = new URL(url).pathname.replace(/\/+$/, "");
    return ACADEMIC_WORK_URL_PATH_RE.test(pathname);
  } catch {
    return false;
  }
}

function hasGenuineMultiAuthorWorkSignal(input: {
  title: string;
  url: string;
  publishedAt: string | null;
  summary: string | null;
  contentKind: FirecrawlContentKind;
}): boolean {
  if (input.publishedAt !== null) return true;
  if (
    input.contentKind === "book" ||
    input.contentKind === "podcast" ||
    input.contentKind === "video" ||
    input.contentKind === "x_article"
  ) {
    return true;
  }
  if (isPureTaxonomyLabel(input.title)) {
    return hasDatedOrExplicitWorkPath(input.url);
  }
  if (input.summary !== null) return true;
  if (hasDescriptiveHeadline(input.title)) return true;
  if (hasDatedOrDeepArticleSlug(input.url)) return true;
  return false;
}

function isLikelyArticleTitle(title: string): boolean {
  const clean = title.trim();
  if (!clean || clean.length > 200) return false;
  if (isChromeOrBoilerplateTitle(clean)) return false;
  const hasCjk = /[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]/.test(clean);
  if (hasCjk) {
    return clean.length >= 4;
  }
  if (clean.length < 10) return false;
  if (!clean.includes(" ") && clean.length < 16) return false;
  return true;
}

function isValidWorkUrl(candidateUrl: string, pageUrl: string): boolean {
  if (SOCIAL_SHARE_HOSTS_OR_PATHS_RE.test(candidateUrl)) return false;
  const canonPage = canonicalizeFirecrawlUrl(pageUrl);
  const canonCand = canonicalizeFirecrawlUrl(candidateUrl);
  if (!canonCand || canonCand === canonPage) return false;

  try {
    const parsed = new URL(candidateUrl);
    if (isChromeOrHelpdeskHost(parsed.hostname)) return false;
    const pathname = parsed.pathname.replace(/\/+$/, "");
    if (!pathname || pathname === "/") return false;
    if (hasStaticAssetExtension(parsed.pathname)) return false;
    if (isRetailOrBookstoreCatalogUrl(parsed)) return false;
    if (FEED_URL_HINT_RE.test(candidateUrl)) return false;
    if (STRICT_PAGINATION_URL_RE.test(candidateUrl)) return false;

    const kind = classifyFirecrawlContentKind(candidateUrl);
    if (kind === "podcast" || kind === "video" || kind === "x_article") {
      return true;
    }

    if (BARE_SECTION_INDEX_PATH_RE.test(pathname)) return false;
    if (NON_ARTICLE_DIRECTORY_PATH_RE.test(pathname)) return false;
    return true;
  } catch {
    return false;
  }
}

function extractImmediateTrailingText(
  markdown: string,
  endOffset: number,
  nextTokenStart?: number
): string {
  const hardEnd = Math.min(
    markdown.length,
    endOffset + 260,
    nextTokenStart !== undefined && nextTokenStart >= endOffset ? nextTokenStart : markdown.length
  );
  const slice = markdown.slice(endOffset, hardEnd);
  const lines = slice.split(/\r?\n/);
  const kept: string[] = [];
  let blankLines = 0;
  for (let i = 0; i < Math.min(lines.length, 4); i += 1) {
    const raw = lines[i].trim();
    if (!raw) {
      blankLines += 1;
      if (kept.length > 0 || blankLines >= 2) break;
      continue;
    }
    if (/^(?:#{1,6}\s|!\[|\[|[-*+]\s|---+$|\*\*\*+$)/.test(raw)) break;
    kept.push(raw);
  }
  return kept.join("\n");
}

function extractImmediateItemAuthorByline(
  evidenceText: string,
  authorName: string | null | undefined
): string | null {
  const cleanAuthor = (authorName || "").trim();
  if (!cleanAuthor || !evidenceText) return null;
  const normalizedAuthor = normalizeAuthorEvidenceText(cleanAuthor);
  if (!normalizedAuthor) return null;
  const leadingBylinePrefix = /^\s*(?:(?:guest essay|guest column|guest columnist|op-ed|opinion|nonfiction review|book review|review|essay|column|article)\s+)?(?:by|written by)\s+/i;
  const mediaCreditBeforeNameRe = /\b(?:photo|photograph|photography|illustration|image|video|credit)s?\b/i;
  for (const rawLine of evidenceText.split(/\r?\n/).slice(0, 4)) {
    const line = cleanMarkdownInlineText(rawLine)
      .replace(/^(?:published|updated|posted)\s*:?\s*/i, "")
      .replace(
        /^(?:20\d{2}-\d{2}-\d{2}|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+20\d{2}|\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+20\d{2})\s*[—–•|:-]+\s*/i,
        ""
      )
      .trim();
    if (!line || line.length > 180) continue;
    const normalizedLine = normalizeAuthorEvidenceText(line);
    if (!normalizedLine) continue;
    // Bibliographic sentences often contain "Title, by Author". Only a leading byline or a
    // bare author line is article authorship evidence; arbitrary "by" phrases inside the
    // first markdown lines are not.
    if (normalizedLine === normalizedAuthor) {
      return cleanAuthor;
    }
    const bylineMatch = leadingBylinePrefix.exec(line);
    if (bylineMatch) {
      const bylineBody = line.slice(bylineMatch[0].length);
      const escapedAuthor = escapeRegExpText(cleanAuthor);
      const completeNameMatch = new RegExp(`(^|[^\\p{L}\\p{N}])${escapedAuthor}(?![\\p{L}\\p{N}])`, "iu").exec(bylineBody);
      const targetIndex = completeNameMatch ? completeNameMatch.index + completeNameMatch[1].length : -1;
      const beforeTarget = bylineBody.slice(0, targetIndex);
      const sentenceBoundaryEvidence = beforeTarget
        .replace(/\b(?:jr|sr|md|phd|esq)\./giu, "")
        .replace(/\b\p{L}\./gu, "");
      if (
        targetIndex >= 0 &&
        targetIndex <= 140 &&
        !/[.;!?]/.test(sentenceBoundaryEvidence) &&
        !/\bby\b/i.test(beforeTarget) &&
        !mediaCreditBeforeNameRe.test(beforeTarget)
      ) {
        return cleanAuthor;
      }
    }
  }
  return null;
}

function extractSummaryAfterToken(
  markdown: string,
  endOffset: number,
  nextTokenStart?: number
): string | null {
  const hardEnd = Math.min(
    markdown.length,
    endOffset + 420,
    nextTokenStart !== undefined && nextTokenStart >= endOffset ? nextTokenStart : markdown.length
  );
  const slice = markdown.slice(endOffset, hardEnd);
  const lines = slice.split(/\r?\n/);
  let blankLines = 0;
  for (let idx = 0; idx < Math.min(lines.length, 4); idx += 1) {
    const raw = lines[idx].trim();
    if (!raw) {
      blankLines += 1;
      if (blankLines >= 2) break;
      continue;
    }
    // Stop if we hit another heading, list item, markdown link, or image
    if (/^(?:#{1,6}\s|!\[|\[|[-*+]\s|---+$|\*\*\*+$)/.test(raw)) break;
    // Strip leading punctuation / date prefix like "Nov 24, 2026 — Actual summary..."
    const afterDash = raw.replace(
      /^(?:(?:published|updated)\s*:?\s*)?(?:20\d{2}-\d{2}-\d{2}|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+20\d{2}|\d{1,2}\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+20\d{2})\s*[—–•|:-]+\s*/i,
      ""
    );
    const cleaned = cleanMarkdownInlineText(afterDash);
    if (!cleaned || isDateOnlyLine(cleaned)) continue;
    if (cleaned.length < 24 || cleaned.length > 340) continue;
    if (BOILERPLATE_TEXT_RE.test(cleaned)) continue;
    // Reject if the line still contains raw markdown link syntax (meaning it's another item)
    if (cleaned.includes("](") || cleaned.includes("http://") || cleaned.includes("https://")) {
      break;
    }
    return sanitizeText(cleaned, 320);
  }
  return null;
}

function extractBioFromMarkdown(markdown: string, displayName: string | null): string | null {
  const lines = markdown.split(/\r?\n/);
  let seenH1 = false;
  for (let i = 0; i < Math.min(lines.length, 40); i += 1) {
    const trimmed = lines[i].trim();
    if (!trimmed) continue;
    if (/^#\s+/.test(trimmed)) {
      seenH1 = true;
      continue;
    }
    if (!seenH1) continue;
    if (/^#{2,6}\s+/.test(trimmed)) break;
    if (trimmed.startsWith("![") || trimmed.startsWith("[") || /^[-*]\s*\[/.test(trimmed)) {
      continue;
    }
    // Strip inline markdown links `[Text](url)` to plain text for bio readability
    const plain = cleanMarkdownInlineText(
      trimmed.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    );
    if (plain.length < 28 || plain.length > 480) continue;
    if (BOILERPLATE_TEXT_RE.test(plain)) continue;
    if (displayName && plain.toLowerCase() === displayName.toLowerCase()) continue;
    return sanitizeText(plain, 500);
  }
  return null;
}

function sortArchivePaginationUrls(urls: string[]): string[] {
  return [...urls].sort((a, b) => {
    const pa = extractPageNumberFromUrl(a);
    const pb = extractPageNumberFromUrl(b);
    if (pa !== null && pb !== null) return pa - pb;
    if (pa !== null) return -1;
    if (pb !== null) return 1;
    return 0;
  });
}

/**
 * Deterministic Markdown + Links author archive parser for Firecrawl v2 `/v2/scrape`
 * (`formats: ["markdown", "links"]`, 1 credit/page — 80% cheaper than 5-credit JSON mode!).
 *
 * Extracts:
 *   - 20-30+ real works with title, absolute URL, published date, summary, cover image,
 *     per-item `source_domain`, and `content_kind` (`article | book | podcast | newsletter | x_article | video`).
 *   - Unseen pagination `nextArchiveUrls` (`?page=2`, `/page/2`, `Older`, `Next`), strictly
 *     filtering out any URL already present in `fetchedPageUrls`.
 *   - Author profile metadata (`display_name`, `bio`, `avatar_url`, `feed_url`, `same_as`).
 */
export function parseArchivePageMarkdownAndLinks(input: {
  pageUrl: string;
  markdown?: string | null;
  links?: string[] | null;
  metadata?: Record<string, unknown> | null;
  authorName?: string | null;
  isPersonalSite?: boolean;
  fetchedPageUrls?: Iterable<string>;
  maxArticles?: number;
}): ParsedArchivePage {
  const pageUrl = sanitizeHttpUrl(input.pageUrl) || input.pageUrl;
  const pageHost = extractDomainFromUrl(pageUrl);
  const markdown = typeof input.markdown === "string" ? input.markdown : "";
  const metadata = input.metadata || {};
  const isPersonalSite = Boolean(input.isPersonalSite);
  const maxArticles = input.maxArticles ?? MAX_ENRICHED_ARTICLES;

  const fetchedLedger = buildCanonicalUrlSet(input.fetchedPageUrls);
  const canonPage = canonicalizeFirecrawlUrl(pageUrl);
  if (canonPage) fetchedLedger.add(canonPage);

  // 1. Metadata-derived author identity signals
  const siteNameHint =
    sanitizeText(
      metadata.ogSiteName ?? metadata["og:site_name"] ?? metadata.siteName ?? metadata.site_name,
      120
    ) || null;
  let displayName: string | null = sanitizeText(metadata.author, 120);
  if (!displayName) {
    const h1Match = /^#\s+([^\n]+)/m.exec(markdown);
    if (h1Match?.[1]) {
      const h1Clean = cleanMarkdownInlineText(
        h1Match[1].replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
      );
      displayName = sanitizeText(
        sanitizeAuthorDisplayName(h1Clean, pageHost, siteNameHint),
        120
      );
    }
  }
  if (!displayName && typeof metadata.title === "string") {
    displayName = sanitizeText(
      sanitizeAuthorDisplayName(metadata.title, pageHost, siteNameHint),
      120
    );
  }
  if (displayName) {
    displayName = sanitizeText(
      sanitizeAuthorDisplayName(displayName, pageHost, siteNameHint),
      120
    );
  }

  const rawMetadataBio = sanitizeText(
    metadata.description ?? metadata.ogDescription ?? metadata["og:description"],
    500
  );
  const rawMarkdownBio = extractBioFromMarkdown(markdown, displayName || input.authorName || null);

  let avatarUrl: string | null = null;
  let feedUrl: string | null = null;
  const sameAsSet = new Set<string>();
  const nextArchiveMap = new Map<string, string>(); // canon -> raw absolute URL

  const recordPaginationUrl = (absUrl: string) => {
    const canon = canonicalizeFirecrawlUrl(absUrl);
    if (!canon || fetchedLedger.has(canon) || nextArchiveMap.has(canon)) return;
    nextArchiveMap.set(canon, absUrl);
  };

  // 2. Scan Markdown tokens once in linear time
  const tokens = scanMarkdownTokens(markdown);
  const coverByCanonUrl = new Map<string, string>();

  // First pass: capture image-only wrapper links `[![alt](img)](articleUrl)` and portrait avatar candidates
  for (const tok of tokens) {
    if (tok.kind === "image") {
      const imgAbs = sanitizeHttpUrl(tok.rawHref, pageUrl);
      if (imgAbs && !avatarUrl && isGoodAvatarCandidateUrl(imgAbs, tok.rawLabel, input.authorName || displayName)) {
        avatarUrl = imgAbs;
      }
      continue;
    }

    const absHref = sanitizeHttpUrl(tok.rawHref, pageUrl);
    if (!absHref) continue;
    const canonHref = canonicalizeFirecrawlUrl(absHref);
    if (tok.embeddedImageUrl) {
      const imgAbs = sanitizeHttpUrl(tok.embeddedImageUrl, pageUrl);
      if (imgAbs && canonHref && !LOGO_OR_ICON_URL_RE.test(imgAbs)) {
        if (!coverByCanonUrl.has(canonHref)) {
          coverByCanonUrl.set(canonHref, imgAbs);
        }
        if (!avatarUrl && isGoodAvatarCandidateUrl(imgAbs, tok.rawLabel, input.authorName || displayName)) {
          avatarUrl = imgAbs;
        }
      }
    }
  }

  // Second pass: classify every Markdown link into feed / pagination / same_as / work article
  const articles: FirecrawlAuthorArticle[] = [];
  const articleIndexByCanon = new Map<string, number>();
  let lastStandaloneImg: { url: string; end: number } | null = null;

  for (let tokIdx = 0; tokIdx < tokens.length; tokIdx += 1) {
    const tok = tokens[tokIdx];
    const nextTokenStart = tokens[tokIdx + 1]?.start;
    if (tok.kind === "image") {
      const imgAbs = sanitizeHttpUrl(tok.rawHref, pageUrl);
      if (imgAbs && !LOGO_OR_ICON_URL_RE.test(imgAbs)) {
        lastStandaloneImg = { url: imgAbs, end: tok.end };
      }
      continue;
    }

    const absHref = sanitizeHttpUrl(tok.rawHref, pageUrl);
    if (!absHref) continue;

    const strippedLabel = stripEmbeddedMarkdownImages(tok.rawLabel);
    const labelLines = strippedLabel
      .split(/\r?\n/)
      .map((l) => cleanMarkdownInlineText(l))
      .filter(Boolean);
    const joinedLabel = labelLines.join(" ").trim();

    if (!feedUrl && isAuthorScopedFeedCandidate(absHref, pageUrl, isPersonalSite)) {
      feedUrl = absHref;
      continue;
    }

    if (isPaginationCandidateUrl(absHref, pageUrl, joinedLabel, isPersonalSite)) {
      recordPaginationUrl(absHref);
      continue;
    }

    if (isSameAsExternalIdentityUrl(absHref, pageHost, input.authorName || displayName)) {
      sameAsSet.add(absHref);
      continue;
    }

    // Skip image-only links without readable text (already recorded in coverByCanonUrl)
    if (labelLines.length === 0) continue;

    if (!isValidWorkUrl(absHref, pageUrl)) continue;

    // Extract title, optional embedded date, and optional embedded summary from multi-line card link
    let titleCandidate = labelLines[0];
    let titleLineIdx = 0;
    if (
      labelLines.length >= 2 &&
      titleCandidate.length < 18 &&
      !titleCandidate.includes("?") &&
      labelLines[1].length >= 18 &&
      !isDateOnlyLine(labelLines[1])
    ) {
      // First line was a section/category kicker (e.g. "Long Read", "Opinion", "Podcast")
      titleCandidate = labelLines[1];
      titleLineIdx = 1;
    }

    if (!isLikelyArticleTitle(titleCandidate)) continue;
    if (input.authorName && isBookReviewAboutAuthor(titleCandidate, input.authorName)) continue;

    const canonHref = canonicalizeFirecrawlUrl(absHref);
    if (!canonHref) continue;

    const trailingContext = extractImmediateTrailingText(markdown, tok.end, nextTokenStart);
    const innerExtraLines = labelLines.slice(titleLineIdx + 1);
    const innerText = innerExtraLines.join(" ");

    const itemEvidenceText = `${innerText}\n${trailingContext}`;
    const publishedAt = extractDateFromUrlOrText(absHref, itemEvidenceText);
    const itemAuthorName = extractImmediateItemAuthorByline(itemEvidenceText, input.authorName);

    let summary: string | null = null;
    for (const extraLine of innerExtraLines) {
      if (isDateOnlyLine(extraLine)) continue;
      if (extraLine.length >= 24 && !BOILERPLATE_TEXT_RE.test(extraLine)) {
        summary = sanitizeText(extraLine, 320);
        break;
      }
    }
    if (!summary) {
      summary = extractSummaryAfterToken(markdown, tok.end, nextTokenStart);
    }

    let coverImageUrl = coverByCanonUrl.get(canonHref) || null;
    if (!coverImageUrl && lastStandaloneImg && tok.start - lastStandaloneImg.end >= 0 && tok.start - lastStandaloneImg.end <= 240) {
      if (lastStandaloneImg.url !== avatarUrl) {
        coverImageUrl = lastStandaloneImg.url;
      }
    }

    const audioUrl = AUDIO_EXT_RE.test(absHref) ? absHref : null;
    const sourceDomain = extractDomainFromUrl(absHref);
    const contentKind = classifyFirecrawlContentKind(absHref, titleCandidate, summary, audioUrl);

    if (
      !isCleanAuthorWorkItem(
        {
          title: titleCandidate,
          url: absHref,
          published_at: publishedAt,
          summary,
          content_kind: contentKind,
          audio_url: audioUrl,
        },
        { authorName: input.authorName, isPersonalSite }
      )
    ) {
      continue;
    }

    const existingIdx = articleIndexByCanon.get(canonHref);
    if (existingIdx !== undefined) {
      const prev = articles[existingIdx];
      if (!prev.cover_image_url && coverImageUrl) prev.cover_image_url = coverImageUrl;
      if (!prev.published_at && publishedAt) prev.published_at = publishedAt;
      if (!prev.summary && summary) prev.summary = summary;
      if (titleCandidate.length > prev.title.length && titleCandidate.length <= 180) {
        prev.title = sanitizeText(titleCandidate, 200) || prev.title;
      }
      continue;
    }

    if (articles.length >= maxArticles) continue;
    articleIndexByCanon.set(canonHref, articles.length);
    articles.push({
      title: sanitizeText(titleCandidate, 200) || titleCandidate,
      url: absHref,
      published_at: publishedAt,
      summary,
      source_name: sourceDomain,
      source_domain: sourceDomain,
      cover_image_url: coverImageUrl,
      author_name: itemAuthorName,
      content_kind: contentKind,
      audio_url: audioUrl,
    });
  }

  // 3. Inspect raw `links[]` returned by Firecrawl v2 `formats: ["markdown", "links"]`
  if (Array.isArray(input.links)) {
    for (const rawLink of input.links) {
      const absLink = sanitizeHttpUrl(rawLink, pageUrl);
      if (!absLink) continue;
      if (!feedUrl && isAuthorScopedFeedCandidate(absLink, pageUrl, isPersonalSite)) {
        feedUrl = absLink;
        continue;
      }
      if (isPaginationCandidateUrl(absLink, pageUrl, "", isPersonalSite)) {
        recordPaginationUrl(absLink);
        continue;
      }
      if (isSameAsExternalIdentityUrl(absLink, pageHost, input.authorName || displayName)) {
        sameAsSet.add(absLink);
      }
    }
  }

  // 4. Metadata fallback for avatarUrl (rejecting site-wide logos/brand SVGs)
  if (!avatarUrl) {
    const ogImg = sanitizeEditorialImageUrl(metadata.ogImage ?? metadata["og:image"], pageUrl, true);
    if (ogImg && !LOGO_OR_ICON_URL_RE.test(ogImg)) {
      avatarUrl = ogImg;
    }
  }

  // 5. Validate bio against extracted articles so CMS archive fallback excerpts / pulled quotes never leak as bio
  const bioOptions = {
    authorName: displayName || input.authorName || null,
    domain: pageHost,
    siteNameHint,
  };
  const bio: string | null =
    sanitizeVerifiedAuthorBio(rawMetadataBio, articles, bioOptions) ||
    sanitizeVerifiedAuthorBio(rawMarkdownBio, articles, bioOptions) ||
    null;

  return {
    url: pageUrl,
    display_name: displayName,
    bio,
    avatar_url: avatarUrl,
    feed_url: feedUrl,
    same_as: Array.from(sameAsSet).slice(0, 20),
    articles,
    nextArchiveUrls: sortArchivePaginationUrls(Array.from(nextArchiveMap.values())).slice(0, 25),
  };
}

function normalizeFirecrawlArticleList(
  rawArticles: unknown,
  baseUrl: string,
  fallbackSourceName: string | null,
  limit = MAX_ENRICHED_ARTICLES,
  cleanOptions?: { authorName?: string | null; isPersonalSite?: boolean }
): FirecrawlAuthorArticle[] {
  if (!Array.isArray(rawArticles)) return [];
  const out: FirecrawlAuthorArticle[] = [];
  const seenUrls = new Set<string>();

  for (const item of rawArticles) {
    if (out.length >= limit) break;
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    const title = sanitizeText(obj.title, 200);
    const url = sanitizeHttpUrl(obj.url, baseUrl);
    if (!title || !url) continue;
    const canonKey = canonicalizeFirecrawlUrl(url) || url.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(canonKey)) continue;
    seenUrls.add(canonKey);

    const sourceDomain = extractDomainFromUrl(url) || fallbackSourceName;
    const summary = sanitizeText(obj.summary ?? obj.description, 320);
    const audioUrl = sanitizeHttpUrl(obj.audio_url ?? obj.audioUrl, url);
    const publishedAt = normalizeIsoDate(obj.published_at ?? obj.publishedDate ?? obj.date);
    const rawKind = typeof obj.content_kind === "string" ? obj.content_kind.trim().toLowerCase() : null;
    const inferredKind = classifyFirecrawlContentKind(url, title, summary, audioUrl);
    const contentKind: FirecrawlContentKind =
      rawKind === "podcast" ||
      rawKind === "newsletter" ||
      rawKind === "x_article" ||
      rawKind === "video"
        ? rawKind
        : rawKind === "article"
          ? inferredKind === "podcast"
            ? "podcast"
            : "article"
          : inferredKind;

    if (
      !isCleanAuthorWorkItem(
        {
          title,
          url,
          published_at: publishedAt,
          summary,
          content_kind: contentKind,
          audio_url: audioUrl,
        },
        cleanOptions
      )
    ) {
      continue;
    }

    const rawSourceName = sanitizeText(obj.source_name, 100);
    const cleanedSourceName =
      rawSourceName && cleanOptions?.authorName
        ? sanitizeAuthorFeedSourceName(rawSourceName, cleanOptions.authorName, sourceDomain)
        : rawSourceName;

    out.push({
      title,
      url,
      published_at: publishedAt,
      summary,
      source_name: cleanedSourceName || sourceDomain,
      source_domain: sourceDomain,
      cover_image_url: sanitizeEditorialImageUrl(
        obj.cover_image_url ?? obj.image ?? obj.imageUrl,
        url,
        false
      ),
      author_name: sanitizeText(obj.author_name ?? obj.author, 100),
      content_kind: contentKind,
      audio_url: audioUrl,
    });
  }
  return out;
}

function parseScrapeDataObject(
  dataObj: Record<string, unknown> | null | undefined,
  fallbackUrl: string,
  options: {
    authorName?: string | null;
    isPersonalSite?: boolean;
    fetchedPageUrls?: Iterable<string>;
  } = {}
): FirecrawlScrapeAuthorResult {
  const metadata = (dataObj?.metadata || {}) as Record<string, unknown>;
  const rawPageStatus = Number(metadata.statusCode ?? metadata.status_code ?? metadata.status);
  const pageStatusCode = Number.isFinite(rawPageStatus) && rawPageStatus > 0 ? Math.trunc(rawPageStatus) : undefined;
  const rawHtml = typeof dataObj?.rawHtml === "string" ? dataObj.rawHtml.slice(0, 256 * 1024) : null;
  const resolvedUrl =
    sanitizeHttpUrl(metadata.sourceURL ?? metadata.url ?? dataObj?.url) || fallbackUrl;
  const jsonBlock = (dataObj?.json ?? dataObj?.extract ?? {}) as Record<string, unknown>;
  const rawMarkdown = typeof dataObj?.markdown === "string" ? dataObj.markdown : null;
  const rawLinks = Array.isArray(dataObj?.links)
    ? dataObj.links.filter((u): u is string => typeof u === "string")
    : null;

  const hasMarkdownOrLinks = Boolean(rawMarkdown || (rawLinks && rawLinks.length > 0));
  const parsedMd = hasMarkdownOrLinks
    ? parseArchivePageMarkdownAndLinks({
        pageUrl: resolvedUrl,
        markdown: rawMarkdown,
        links: rawLinks,
        metadata,
        authorName: options.authorName,
        isPersonalSite: options.isPersonalSite,
        fetchedPageUrls: options.fetchedPageUrls,
      })
    : null;

  const resolvedHost = extractDomainFromUrl(resolvedUrl);
  const siteNameHint =
    sanitizeText(
      metadata.ogSiteName ?? metadata["og:site_name"] ?? metadata.siteName ?? metadata.site_name,
      120
    ) || null;
  const rawDisplayName =
    sanitizeText(jsonBlock.display_name ?? jsonBlock.name, 120) ||
    parsedMd?.display_name ||
    null;
  const displayName = rawDisplayName
    ? sanitizeText(sanitizeAuthorDisplayName(rawDisplayName, resolvedHost, siteNameHint), 120)
    : null;
  const avatarUrl =
    sanitizeEditorialImageUrl(jsonBlock.avatar_url ?? jsonBlock.avatarUrl, resolvedUrl, true) ||
    sanitizeEditorialImageUrl(parsedMd?.avatar_url, resolvedUrl, true) ||
    null;
  const feedUrl =
    sanitizeHttpUrl(jsonBlock.feed_url ?? jsonBlock.feedUrl, resolvedUrl) ||
    parsedMd?.feed_url ||
    null;

  const sameAsSet = new Set<string>();
  if (Array.isArray(jsonBlock.same_as)) {
    for (const candidate of jsonBlock.same_as) {
      const clean = sanitizeHttpUrl(candidate, resolvedUrl);
      if (clean) sameAsSet.add(clean);
    }
  }
  for (const sa of parsedMd?.same_as || []) {
    sameAsSet.add(sa);
  }

  const jsonArticles = normalizeFirecrawlArticleList(
    jsonBlock.articles,
    resolvedUrl,
    resolvedHost,
    MAX_ENRICHED_ARTICLES,
    { authorName: options.authorName, isPersonalSite: options.isPersonalSite }
  );
  const mdArticles = parsedMd?.articles || [];

  const mergedArticles: FirecrawlAuthorArticle[] = [];
  const seenUrls = new Set<string>();
  for (const art of [...jsonArticles, ...mdArticles]) {
    if (mergedArticles.length >= MAX_ENRICHED_ARTICLES) break;
    const key = canonicalizeFirecrawlUrl(art.url) || art.url.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(key)) continue;
    seenUrls.add(key);
    mergedArticles.push(art);
  }

  const bioOptions = {
    authorName: displayName || options.authorName || null,
    domain: resolvedHost,
    siteNameHint,
  };
  const bioCandidates = [
    sanitizeText(jsonBlock.bio ?? jsonBlock.description, 500),
    parsedMd?.bio || null,
    sanitizeText(metadata.description ?? metadata.ogDescription ?? metadata["og:description"], 500),
  ];
  let bio: string | null = null;
  for (const candidate of bioCandidates) {
    const verified = sanitizeVerifiedAuthorBio(candidate, mergedArticles, bioOptions);
    if (verified) {
      bio = verified;
      break;
    }
  }

  const targetPageFailed = pageStatusCode !== undefined && pageStatusCode >= 400;

  return {
    ok: !targetPageFailed,
    url: resolvedUrl,
    display_name: displayName,
    bio,
    avatar_url: avatarUrl,
    feed_url: feedUrl,
    same_as: Array.from(sameAsSet).slice(0, 20),
    articles: mergedArticles,
    next_archive_urls: parsedMd?.nextArchiveUrls || [],
    rawHtml,
    pageStatusCode,
    error: targetPageFailed ? `target_status_${pageStatusCode}` : undefined,
  };
}

export async function firecrawlFetchJson(
  transport: FirecrawlResolvedTransport,
  path: string,
  options: {
    method?: "GET" | "POST";
    body?: Record<string, unknown>;
    timeoutMs?: number;
    fetchFn?: typeof fetch;
    action?: string;
  } = {}
): Promise<{ ok: boolean; status: number; data: Record<string, unknown> | null; error?: string }> {
  if (transport.mode === "unconfigured" || !transport.baseUrl) {
    return { ok: false, status: 0, data: null, error: "unconfigured" };
  }
  if (!options.fetchFn && authorDeadlineReached()) {
    return { ok: false, status: 0, data: null, error: "author_deadline" };
  }
  const controller = new AbortController();
  const requestedTimeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const remainingBudgetMs = options.fetchFn ? Number.POSITIVE_INFINITY : authorRemainingBudgetMs();
  const timeoutMs = Number.isFinite(remainingBudgetMs)
    ? Math.min(requestedTimeoutMs, Math.max(1, remainingBudgetMs))
    : requestedTimeoutMs;
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  const url = `${transport.baseUrl}${path.startsWith("/") ? path : `/${path}`}`;

  try {
    const httpFetch = options.fetchFn ?? authorFetch;
    const headers = { ...transport.headers };
    if (transport.mode === "cf_ai_gateway_byok" && options.action) {
      headers["cf-aig-metadata"] = edgeAIGatewayMetadata(
        options.action,
        "system_author_enrichment"
      );
    }
    const resp = await httpFetch(url, {
      method: options.method ?? "POST",
      signal: controller.signal,
      headers,
      ...(options.body !== undefined ? { body: JSON.stringify(options.body) } : {}),
    });
    if (!resp.ok) {
      const errText = await resp.text().catch(() => "");
      return {
        ok: false,
        status: resp.status,
        data: null,
        error: errText.slice(0, 240) || `HTTP ${resp.status}`,
      };
    }
    const json = (await resp.json().catch(() => null)) as Record<string, unknown> | null;
    if (!json || typeof json !== "object") {
      return { ok: false, status: resp.status, data: null, error: "invalid_json_response" };
    }
    return { ok: true, status: resp.status, data: json };
  } catch (err) {
    return {
      ok: false,
      status: 0,
      data: null,
      error: err instanceof Error ? err.message.slice(0, 200) : String(err),
    };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * 1. Firecrawl Cloud `/v2/search` — supports v2 `sources: [{ type: "web" }, { type: "news" }]`,
 *    optional domain scoping, time filtering (`tbs`), and strict <= 10 total result cap (2 credits max).
 *    Because Firecrawl v2 applies `limit` per source, per-source `limit` is capped at
 *    `Math.max(1, Math.floor(cappedTotalLimit / sourceCount))`.
 */
export async function firecrawlSearch(
  env: FirecrawlEnv | undefined,
  options: FirecrawlSearchOptions
): Promise<FirecrawlSearchResponse> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured") {
    return { ok: false, results: [], images: [], error: "unconfigured" };
  }

  let effectiveQuery = options.query.trim();
  if (!effectiveQuery) {
    return { ok: false, results: [], images: [], error: "empty_query" };
  }
  if (options.domains && options.domains.length > 0 && !/\bsite:/i.test(effectiveQuery)) {
    const cleanDomains = options.domains
      .map((d) => d.trim().toLowerCase().replace(/^www\./, ""))
      .filter(Boolean);
    if (cleanDomains.length === 1) {
      effectiveQuery = `${effectiveQuery} site:${cleanDomains[0]}`;
    } else if (cleanDomains.length > 1) {
      effectiveQuery = `${effectiveQuery} (${cleanDomains.map((d) => `site:${d}`).join(" OR ")})`;
    }
  }

  const normalizedSources: FirecrawlSearchSourceObject[] = [];
  const seenSourceTypes = new Set<FirecrawlSearchSourceType>();
  const addSource = (srcType: FirecrawlSearchSourceType) => {
    if (!seenSourceTypes.has(srcType)) {
      seenSourceTypes.add(srcType);
      normalizedSources.push({ type: srcType });
    }
  };

  if (options.sources && options.sources.length > 0) {
    for (const s of options.sources) {
      const t = typeof s === "string" ? s : s.type;
      if (t === "web" || t === "news" || t === "images") {
        addSource(t);
      }
    }
  }

  const extraCategories: string[] = [];
  if (options.categories && options.categories.length > 0) {
    for (const cat of options.categories) {
      if (cat === "web" || cat === "news" || cat === "images") {
        if (!options.sources || options.sources.length === 0) {
          addSource(cat);
        }
      } else {
        extraCategories.push(cat);
      }
    }
  }

  const totalCap = Math.max(
    1,
    Math.min(MAX_FIRECRAWL_SEARCH_LIMIT, options.limit ?? MAX_FIRECRAWL_SEARCH_LIMIT)
  );
  const sourceCount = Math.max(1, normalizedSources.length);
  const perSourceLimit = Math.max(1, Math.floor(totalCap / sourceCount));

  const payload: Record<string, unknown> = {
    query: effectiveQuery,
    limit: perSourceLimit,
  };
  if (normalizedSources.length > 0) {
    payload.sources = normalizedSources;
  }
  if (options.tbs) payload.tbs = options.tbs;
  if (extraCategories.length > 0) {
    payload.categories = extraCategories;
  }
  if (options.scrapeOptions) {
    payload.scrapeOptions = options.scrapeOptions;
  }

  const res = await firecrawlFetchJson(transport, "/search", {
    method: "POST",
    body: payload,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    action: "authors:firecrawl_search",
  });
  if (!res.ok || !res.data) {
    return { ok: false, results: [], images: [], httpStatus: res.status, error: res.error };
  }

  const rawData = res.data.data;
  const results: FirecrawlSearchResultItem[] = [];
  const images: Array<{ title: string; imageUrl: string; url: string }> = [];
  const seenUrls = new Set<string>();

  const pushWebOrNewsItem = (item: unknown, category?: string) => {
    if (!item || typeof item !== "object") return;
    const obj = item as Record<string, unknown>;
    const url = sanitizeHttpUrl(obj.url ?? obj.link);
    const title = sanitizeText(obj.title, 200);
    if (!url || !title || isRetiredSubstackArchive(url)) return;
    const key = canonicalizeFirecrawlUrl(url) || url.toLowerCase().replace(/\/+$/, "");
    if (seenUrls.has(key)) return;
    seenUrls.add(key);

    const meta = (obj.metadata || {}) as Record<string, unknown>;
    results.push({
      title,
      url,
      description: sanitizeText(obj.description ?? obj.snippet ?? meta.description, 320),
      publishedAt: normalizeIsoDate(
        obj.date ??
          obj.publishedDate ??
          obj.published_at ??
          meta.publishedTime ??
          meta["article:published_time"] ??
          meta.published_time
      ),
      imageUrl: sanitizeEditorialImageUrl(
        obj.imageUrl ??
          obj.image ??
          meta.ogImage ??
          meta["og:image"] ??
          meta.twitterImage ??
          meta["twitter:image"],
        url,
        false
      ),
      author: sanitizeText(obj.author ?? meta.author, 100),
      category,
      markdown: typeof obj.markdown === "string" ? obj.markdown.slice(0, 4000) : null,
    });
  };

  if (Array.isArray(rawData)) {
    for (const item of rawData) pushWebOrNewsItem(item, "web");
  } else if (rawData && typeof rawData === "object") {
    const grouped = rawData as Record<string, unknown>;
    if (Array.isArray(grouped.web)) {
      for (const item of grouped.web) pushWebOrNewsItem(item, "web");
    }
    if (Array.isArray(grouped.news)) {
      for (const item of grouped.news) pushWebOrNewsItem(item, "news");
    }
    if (Array.isArray(grouped.images)) {
      for (const img of grouped.images) {
        if (!img || typeof img !== "object") continue;
        const obj = img as Record<string, unknown>;
        const imageUrl = sanitizeHttpUrl(obj.imageUrl ?? obj.image);
        const pageUrl = sanitizeHttpUrl(obj.url ?? obj.link) || imageUrl;
        if (!imageUrl || !pageUrl) continue;
        images.push({
          title: sanitizeText(obj.title, 160) || "",
          imageUrl,
          url: pageUrl,
        });
      }
    }
  }

  return { ok: true, results, images, httpStatus: res.status };
}

/**
 * 2. Firecrawl Cloud `/v2/scrape` — defaults to `formats: ["markdown", "links"]` (1 credit/page!)
 *    with deterministic Markdown + Links author archive parsing. Respects `fetchedPageUrls` ledger
 *    to guarantee zero duplicate credits.
 */
export async function firecrawlScrapeAuthor(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: FirecrawlScrapeAuthorOptions = {}
): Promise<FirecrawlScrapeAuthorResult | null> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = isRetiredSubstackArchive(targetUrl) ? null : sanitizeHttpUrl(targetUrl);
  if (transport.mode === "unconfigured" || !cleanUrl) return null;

  const fetchedLedger = buildCanonicalUrlSet(options.fetchedPageUrls);
  if (isUrlInCanonicalSet(cleanUrl, fetchedLedger)) {
    return {
      ok: true,
      url: cleanUrl,
      display_name: null,
      bio: null,
      avatar_url: null,
      feed_url: null,
      same_as: [],
      articles: [],
      next_archive_urls: [],
      skippedAlreadyFetched: true,
    };
  }

  let formats: Array<string | Record<string, unknown>> = options.includeRawHtml === true
    ? ["markdown", "links", "rawHtml"]
    : ["markdown", "links"];
  if (options.useJsonMode === true) {
    const authorFocus = options.authorName?.trim()
      ? ` specifically for author "${options.authorName.trim()}"`
      : "";
    const prompt =
      `Extract the author profile metadata (display_name, concise bio, personal portrait avatar_url — NEVER a publication logo, ` +
      `author-scoped RSS/Atom feed_url if linked, verified external same_as profile URLs) and the list of published articles/essays ` +
      `written${authorFocus} on this page (with title, absolute url, published_at, summary, and cover_image_url).`;
    formats = [
      "markdown",
      "links",
      ...(options.includeRawHtml === true ? ["rawHtml"] : []),
      {
        type: "json",
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt,
      },
    ];
  }

  const res = await firecrawlFetchJson(transport, "/scrape", {
    method: "POST",
    body: {
      url: cleanUrl,
      formats,
      onlyMainContent: true,
    },
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    action: "authors:firecrawl_profile_scrape",
  });

  if (!res.ok || !res.data) {
    return {
      ok: false,
      url: cleanUrl,
      display_name: null,
      bio: null,
      avatar_url: null,
      feed_url: null,
      same_as: [],
      articles: [],
      next_archive_urls: [],
      httpStatus: res.status,
      error: res.error,
    };
  }

  const dataObj = (res.data.data ?? res.data) as Record<string, unknown>;
  const parsed = parseScrapeDataObject(dataObj, cleanUrl, {
    authorName: options.authorName,
    isPersonalSite: options.isPersonalSite,
    fetchedPageUrls: fetchedLedger,
  });
  parsed.httpStatus = res.status;
  return parsed;
}

/**
 * 3. Firecrawl Cloud `/v2/map` — fast discovery of author profile & archive pagination URLs (1 credit).
 */
export async function firecrawlMap(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: FirecrawlMapOptions = {}
): Promise<FirecrawlMapResponse> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = isRetiredSubstackArchive(targetUrl) ? null : sanitizeHttpUrl(targetUrl);
  if (transport.mode === "unconfigured" || !cleanUrl) {
    return {
      ok: false,
      links: [],
      error: transport.mode === "unconfigured" ? "unconfigured" : "invalid_url",
    };
  }

  const body: Record<string, unknown> = {
    url: cleanUrl,
    limit: Math.max(1, Math.min(100, options.limit ?? 25)),
  };
  if (options.search?.trim()) body.search = options.search.trim();
  if (options.includeSubdomains !== undefined) {
    body.includeSubdomains = options.includeSubdomains;
  }

  const res = await firecrawlFetchJson(transport, "/map", {
    method: "POST",
    body,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    action: "authors:firecrawl_archive_map",
  });
  if (!res.ok || !res.data) {
    return { ok: false, links: [], httpStatus: res.status, error: res.error };
  }

  const rawLinks = Array.isArray(res.data.links)
    ? res.data.links
    : Array.isArray((res.data.data as Record<string, unknown> | undefined)?.links)
      ? ((res.data.data as Record<string, unknown>).links as unknown[])
      : [];

  const links: string[] = [];
  const seen = new Set<string>();
  for (const raw of rawLinks) {
    const candidate =
      typeof raw === "string"
        ? raw
        : raw && typeof raw === "object"
          ? (raw as Record<string, unknown>).url
          : null;
    const clean = sanitizeHttpUrl(candidate, cleanUrl);
    if (!clean) continue;
    const key = canonicalizeFirecrawlUrl(clean) || clean.toLowerCase().replace(/\/+$/, "");
    if (seen.has(key)) continue;
    seen.add(key);
    links.push(clean);
  }

  return { ok: true, links, httpStatus: res.status };
}

/**
 * 4. Firecrawl Cloud `/v2/batch/scrape` — paginated author archive extraction using 1-credit/page
 *    `formats: ["markdown", "links"]` by default, strictly skipping any URL already in `fetchedPageUrls`.
 */
export async function firecrawlBatchScrape(
  env: FirecrawlEnv | undefined,
  urls: string[],
  options: FirecrawlBatchScrapeOptions = {}
): Promise<FirecrawlBatchScrapeResponse> {
  const transport = resolveFirecrawlTransport(env);
  const fetchedLedger = buildCanonicalUrlSet(options.fetchedPageUrls);

  const unseenUrls: string[] = [];
  const seenInput = new Set<string>();
  let skippedAlreadyFetchedCount = 0;

  for (const raw of urls) {
    const clean = sanitizeHttpUrl(raw);
    if (!clean || isRetiredSubstackArchive(clean)) continue;
    const canon = canonicalizeFirecrawlUrl(clean);
    if (!canon || seenInput.has(canon)) continue;
    seenInput.add(canon);
    if (fetchedLedger.has(canon)) {
      skippedAlreadyFetchedCount += 1;
      continue;
    }
    unseenUrls.push(clean);
    if (unseenUrls.length >= MAX_BATCH_ARCHIVE_URLS) break;
  }

  if (transport.mode === "unconfigured") {
    return {
      ok: false,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      skippedAlreadyFetchedCount,
      error: "unconfigured",
    };
  }

  if (unseenUrls.length === 0) {
    return {
      ok: skippedAlreadyFetchedCount > 0,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      skippedAlreadyFetchedCount,
      ...(skippedAlreadyFetchedCount === 0 ? { error: "no_valid_urls" } : {}),
    };
  }

  let formats: Array<string | Record<string, unknown>> = ["markdown", "links"];
  if (options.useJsonMode === true) {
    const authorFocus = options.authorName?.trim()
      ? ` written by "${options.authorName.trim()}"`
      : "";
    formats = [
      "markdown",
      "links",
      {
        type: "json",
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt: `Extract author bio, portrait avatar_url, and all listed articles${authorFocus} from each archive page.`,
      },
    ];
  }

  const res = await firecrawlFetchJson(transport, "/batch/scrape", {
    method: "POST",
    body: {
      urls: unseenUrls,
      formats,
      onlyMainContent: true,
    },
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    action: "authors:firecrawl_batch_scrape",
  });

  if (!res.ok || !res.data) {
    return {
      ok: false,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      skippedAlreadyFetchedCount,
      httpStatus: res.status,
      error: res.error,
    };
  }

  for (const u of unseenUrls) {
    const canon = canonicalizeFirecrawlUrl(u);
    if (canon) fetchedLedger.add(canon);
  }

  const jobId = typeof res.data.id === "string" ? res.data.id : undefined;
  let rawPages: unknown[] = Array.isArray(res.data.data) ? res.data.data : [];

  const maxPolls = Math.max(0, Math.min(3, options.maxPollAttempts ?? 2));
  const pollIntervalMs = Math.max(50, Math.min(1500, options.pollIntervalMs ?? 400));
  if (rawPages.length === 0 && jobId && maxPolls > 0) {
    for (let attempt = 0; attempt < maxPolls; attempt += 1) {
      await authorDelay(pollIntervalMs);
      const statusRes = await firecrawlFetchJson(
        transport,
        `/batch/scrape/${encodeURIComponent(jobId)}`,
        {
          method: "GET",
          timeoutMs: 4_000,
          action: "authors:firecrawl_batch_status",
        }
      );
      if (!statusRes.ok || !statusRes.data) break;
      if (Array.isArray(statusRes.data.data) && statusRes.data.data.length > 0) {
        rawPages = statusRes.data.data;
        if (statusRes.data.status === "completed") break;
      }
      if (statusRes.data.status === "failed" || statusRes.data.status === "cancelled") break;
    }
  }

  const pages: FirecrawlScrapeAuthorResult[] = [];
  const mergedArticles: FirecrawlAuthorArticle[] = [];
  const seenArticleUrls = new Set<string>();
  const nextArchiveMap = new Map<string, string>();

  for (let i = 0; i < rawPages.length; i += 1) {
    const raw = rawPages[i];
    if (!raw || typeof raw !== "object") continue;
    const parsed = parseScrapeDataObject(
      raw as Record<string, unknown>,
      unseenUrls[i] || unseenUrls[0],
      {
        authorName: options.authorName,
        isPersonalSite: options.isPersonalSite,
        fetchedPageUrls: fetchedLedger,
      }
    );
    const resolvedCanon = canonicalizeFirecrawlUrl(parsed.url);
    if (resolvedCanon) fetchedLedger.add(resolvedCanon);
    pages.push(parsed);

    for (const art of parsed.articles) {
      const k = canonicalizeFirecrawlUrl(art.url) || art.url.toLowerCase().replace(/\/+$/, "");
      if (seenArticleUrls.has(k)) continue;
      seenArticleUrls.add(k);
      mergedArticles.push(art);
    }
    for (const nextUrl of parsed.next_archive_urls || []) {
      const nk = canonicalizeFirecrawlUrl(nextUrl);
      if (nk && !fetchedLedger.has(nk) && !nextArchiveMap.has(nk)) {
        nextArchiveMap.set(nk, nextUrl);
      }
    }
  }

  return {
    ok: true,
    jobId,
    pages,
    articles: mergedArticles.slice(0, MAX_ENRICHED_ARTICLES),
    fetchedPageUrls: Array.from(fetchedLedger),
    nextArchiveUrls: sortArchivePaginationUrls(Array.from(nextArchiveMap.values())).slice(0, 25),
    skippedAlreadyFetchedCount,
    httpStatus: res.status,
  };
}

/**
 * 5. Firecrawl Cloud `/v2/crawl` — multi-page author archive crawl using 1-credit/page
 *    `formats: ["markdown", "links"]` and v2 `maxDiscoveryDepth`, strictly respecting `fetchedPageUrls`.
 */
export async function firecrawlCrawl(
  env: FirecrawlEnv | undefined,
  targetUrl: string,
  options: FirecrawlCrawlOptions = {}
): Promise<FirecrawlCrawlResponse> {
  const transport = resolveFirecrawlTransport(env);
  const cleanUrl = isRetiredSubstackArchive(targetUrl) ? null : sanitizeHttpUrl(targetUrl);
  const fetchedLedger = buildCanonicalUrlSet(options.fetchedPageUrls);

  if (transport.mode === "unconfigured" || !cleanUrl) {
    return {
      ok: false,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      error: transport.mode === "unconfigured" ? "unconfigured" : "invalid_url",
    };
  }

  if (isUrlInCanonicalSet(cleanUrl, fetchedLedger)) {
    return {
      ok: true,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      skippedAlreadyFetched: true,
    };
  }

  let formats: Array<string | Record<string, unknown>> = ["markdown", "links"];
  if (options.useJsonMode === true) {
    const authorFocus = options.authorName?.trim()
      ? ` written by "${options.authorName.trim()}"`
      : "";
    formats = [
      "markdown",
      "links",
      {
        type: "json",
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        prompt: `Extract author metadata and all articles${authorFocus} across this multi-page author archive.`,
      },
    ];
  }

  const discoveryDepth = Math.max(
    1,
    Math.min(3, options.maxDiscoveryDepth ?? options.maxDepth ?? 2)
  );
  const body: Record<string, unknown> = {
    url: cleanUrl,
    limit: Math.max(1, Math.min(15, options.limit ?? 8)),
    maxDiscoveryDepth: discoveryDepth,
    scrapeOptions: {
      formats,
      onlyMainContent: true,
    },
  };
  if (options.includePaths && options.includePaths.length > 0) {
    body.includePaths = options.includePaths;
  }
  if (options.excludePaths && options.excludePaths.length > 0) {
    body.excludePaths = options.excludePaths;
  }

  const res = await firecrawlFetchJson(transport, "/crawl", {
    method: "POST",
    body,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    action: "authors:firecrawl_crawl",
  });
  if (!res.ok || !res.data) {
    return {
      ok: false,
      pages: [],
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      nextArchiveUrls: [],
      httpStatus: res.status,
      error: res.error,
    };
  }

  const startCanon = canonicalizeFirecrawlUrl(cleanUrl);
  if (startCanon) fetchedLedger.add(startCanon);

  const jobId = typeof res.data.id === "string" ? res.data.id : undefined;
  let rawPages: unknown[] = Array.isArray(res.data.data) ? res.data.data : [];

  const maxPolls = Math.max(0, Math.min(3, options.maxPollAttempts ?? 2));
  const pollIntervalMs = Math.max(50, Math.min(1500, options.pollIntervalMs ?? 500));
  if (rawPages.length === 0 && jobId && maxPolls > 0) {
    for (let attempt = 0; attempt < maxPolls; attempt += 1) {
      await authorDelay(pollIntervalMs);
      const statusRes = await firecrawlFetchJson(transport, `/crawl/${encodeURIComponent(jobId)}`, {
        method: "GET",
        timeoutMs: 4_000,
        action: "authors:firecrawl_crawl_status",
      });
      if (!statusRes.ok || !statusRes.data) break;
      if (Array.isArray(statusRes.data.data) && statusRes.data.data.length > 0) {
        rawPages = statusRes.data.data;
        if (statusRes.data.status === "completed") break;
      }
      if (statusRes.data.status === "failed" || statusRes.data.status === "cancelled") break;
    }
  }

  const pages: FirecrawlScrapeAuthorResult[] = [];
  const mergedArticles: FirecrawlAuthorArticle[] = [];
  const seenArticleUrls = new Set<string>();
  const nextArchiveMap = new Map<string, string>();

  for (const raw of rawPages) {
    if (!raw || typeof raw !== "object") continue;
    const parsed = parseScrapeDataObject(raw as Record<string, unknown>, cleanUrl, {
      authorName: options.authorName,
      isPersonalSite: options.isPersonalSite,
      fetchedPageUrls: fetchedLedger,
    });
    const resolvedCanon = canonicalizeFirecrawlUrl(parsed.url);
    if (resolvedCanon) fetchedLedger.add(resolvedCanon);
    pages.push(parsed);

    for (const art of parsed.articles) {
      const k = canonicalizeFirecrawlUrl(art.url) || art.url.toLowerCase().replace(/\/+$/, "");
      if (seenArticleUrls.has(k)) continue;
      seenArticleUrls.add(k);
      mergedArticles.push(art);
    }
    for (const nextUrl of parsed.next_archive_urls || []) {
      const nk = canonicalizeFirecrawlUrl(nextUrl);
      if (nk && !fetchedLedger.has(nk) && !nextArchiveMap.has(nk)) {
        nextArchiveMap.set(nk, nextUrl);
      }
    }
  }

  return {
    ok: true,
    jobId,
    pages,
    articles: mergedArticles.slice(0, MAX_ENRICHED_ARTICLES),
    fetchedPageUrls: Array.from(fetchedLedger),
    nextArchiveUrls: sortArchivePaginationUrls(Array.from(nextArchiveMap.values())).slice(0, 25),
    httpStatus: res.status,
  };
}

/**
 * 6. Firecrawl Cloud v2 Monitor / Change-Tracking configuration payload for tracking
 *    author page bibliography & profile updates over time.
 */
export function firecrawlMonitorPayload(
  targetUrl: string,
  options: { authorId?: string; authorName?: string; tag?: string } = {}
): FirecrawlMonitorRequestPayload | null {
  const cleanUrl = isRetiredSubstackArchive(targetUrl) ? null : sanitizeHttpUrl(targetUrl);
  if (!cleanUrl) return null;
  const safeTag =
    (options.tag || (options.authorId ? `author:${options.authorId}` : "author:monitor"))
      .replace(/[^a-zA-Z0-9:._-]/g, "_")
      .slice(0, 80);

  return {
    url: cleanUrl,
    formats: [
      "markdown",
      {
        type: "changeTracking",
        modes: ["git-diff", "json"],
        schema: AUTHOR_PROFILE_JSON_SCHEMA,
        tag: safeTag,
        prompt: options.authorName
          ? `Track newly published articles, bio edits, or portrait updates for author "${options.authorName}".`
          : "Track newly published articles, bio edits, or portrait updates on this author page.",
      },
    ],
  };
}

function namesRoughlyMatch(targetName: string, candidateName: string): boolean {
  const a = targetName.trim().toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  const b = candidateName.trim().toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, " ").trim();
  if (!a || !b) return false;
  if (a === b || a.includes(b) || b.includes(a)) return true;
  const tokensA = a.split(/\s+/).filter((t) => t.length >= 2);
  const tokensB = new Set(b.split(/\s+/).filter((t) => t.length >= 2));
  if (tokensA.length === 0) return false;
  return tokensA.every((tok) => tokensB.has(tok));
}

const PROFILE_FEED_SUFFIX_RE =
  /(?:\/(?:feed|rss|rss\.xml|atom\.xml|feed\.xml|index\.xml)\/?|\.(?:rss|xml))$/i;

function normalizeProfileCandidateUrl(rawUrl: string): { profileUrl: string; discoveredFeedUrl: string | null } {
  try {
    const parsed = new URL(rawUrl);
    parsed.hash = "";
    let discoveredFeedUrl: string | null = null;
    if (PROFILE_FEED_SUFFIX_RE.test(parsed.pathname)) {
      discoveredFeedUrl = parsed.toString();
      parsed.search = "";
      parsed.pathname = parsed.pathname.replace(PROFILE_FEED_SUFFIX_RE, "/");
    } else if (/\/page\/\d+\/?$/i.test(parsed.pathname)) {
      parsed.search = "";
      parsed.pathname = parsed.pathname.replace(/\/page\/\d+\/?$/i, "/");
    }
    return { profileUrl: parsed.toString(), discoveredFeedUrl };
  } catch {
    return { profileUrl: rawUrl, discoveredFeedUrl: null };
  }
}

function profileUrlMatchesAuthorTokens(url: string, authorName: string): boolean {
  const cleanAuthor = authorName.trim().toLowerCase();
  if (!cleanAuthor) return false;
  const slug = cleanAuthor.replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
  const compact = cleanAuthor.replace(/[^a-z0-9]+/g, "");
  const tokens = cleanAuthor
    .replace(/[^a-z0-9\s]+/g, " ")
    .split(/\s+/)
    .filter((t) => t.length >= 2);
  try {
    const parsed = new URL(url);
    const path = parsed.pathname.toLowerCase().replace(/\/+$/, "");
    const pathCompact = path.replace(/[^a-z0-9]+/g, "");
    if (slug.length >= 4 && (path.includes(slug) || pathCompact.includes(compact))) {
      return true;
    }
    if (tokens.length >= 2 && tokens.every((tok) => path.includes(tok))) {
      return true;
    }
    const segs = path.split("/").filter(Boolean);
    const leaf = segs[segs.length - 1] || "";
    const leafCompact = leaf.replace(/[^a-z0-9]+/g, "");
    if (tokens.some((tok) => tok.length >= 4 && (leaf === tok || leafCompact === tok))) {
      return true;
    }
    if (!path || path === "/") {
      const hostStem =
        parsed.hostname
          .toLowerCase()
          .replace(/^www\./, "")
          .split(".")[0]
          ?.replace(/[^a-z0-9]/g, "") || "";
      if (compact.length >= 6 && hostStem.includes(compact)) return true;
    }
  } catch {
    return false;
  }
  return false;
}

export function isHighPrecisionEditorialArchiveUrl(url: string, authorName: string): boolean {
  if (!profileUrlMatchesAuthorTokens(url, authorName)) return false;
  try {
    const pathname = new URL(url).pathname.toLowerCase();
    if (/\/author\/(?:list|show)\/[^/?#]+/i.test(pathname)) return false;
    if (/\/authors?\/\d{2,}(?:[/.-]|\/)/i.test(pathname)) return false;
    return /\/(?:by|author|authors|writer|writers|columnist|columnists|journalist|journalists)\/[^/?#]+/i.test(
      pathname
    );
  } catch {
    return false;
  }
}

function scoreDiscoveredProfileUrl(
  url: string,
  cleanDomain: string,
  cleanAuthor: string
): number {
  let score = 0;
  const host = extractDomainFromUrl(url) || "";
  if (isChromeOrHelpdeskHost(host)) return -1000;
  let pathname = "/";
  try {
    pathname = new URL(url).pathname.toLowerCase().replace(/\/+$/, "") || "/";
  } catch {
    return -1000;
  }

  if (cleanDomain && host === cleanDomain) {
    score += 1000;
  }
  if (cleanAuthor && profileUrlMatchesAuthorTokens(url, cleanAuthor)) {
    score += 120;
  }
  if (FEED_URL_HINT_RE.test(url)) {
    score -= 300;
  } else if (STRICT_PAGINATION_URL_RE.test(url)) {
    score -= 150;
  } else {
    score += 50;
  }

  if (
    /\/(?:profile|profiles|author|authors|writer|writers|columnist|columnists|journalist|journalists|by)\/[^/?#]+/i.test(
      pathname
    )
  ) {
    score += 80;
    // Editorial publication archives usually expose the human directly at `/by/<name>` or
    // singular `/author|writer|columnist/<name>`. Book catalog/profile databases more often
    // use plural `/authors/<numeric-id>/<name>` or `/author/list|show/<id>`; those are useful
    // metadata but must not consume sparse-textual editorial archive scrape slots first.
    if (/\/by\/[^/?#]+/i.test(pathname)) {
      score += 70;
    } else if (/\/(?:author|writer|columnist|journalist)\/[^/?#]+/i.test(pathname)) {
      score += 40;
    }
    if (/\/authors?\/\d{2,}(?:[/.-]|\/)/i.test(pathname)) {
      score -= 120;
    }
    if (/\/author\/(?:list|show)\/[^/?#]+/i.test(pathname)) {
      score -= 160;
    }
  } else if (NEWSLETTER_PLATFORM_SUFFIXES.some((s) => host.endsWith(s)) && pathname === "/") {
    score += 60;
  } else if (/\/(?:people|staff|faculty)\/[^/?#]+/i.test(pathname)) {
    score -= 40;
  } else if (/\/contributors?\/[^/?#]+/i.test(pathname)) {
    score -= 80;
  }

  if (host.endsWith(".edu") || /\.ac\.[a-z]{2}$/.test(host)) {
    score -= 60;
  }
  if (
    /(?:book(?:s|group|shop|store)?|publish(?:ing|er)?|store|shop)/i.test(host) &&
    host !== cleanDomain
  ) {
    score -= 60;
  }

  return score;
}

function normalizeAuthorEvidenceText(value: string): string {
  return value
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function hasCompleteAuthorNameEvidence(authorName: string, url: string, title?: string | null): boolean {
  const fullName = normalizeAuthorEvidenceText(authorName);
  if (!fullName) return false;
  const urlText = normalizeAuthorEvidenceText(url);
  const titleText = normalizeAuthorEvidenceText(title || "");
  const needle = ` ${fullName} `;
  if (` ${urlText} `.includes(needle) || ` ${titleText} `.includes(needle)) return true;
  // Academic and personal bibliography systems often use compact full-name slugs/hosts
  // (`svenbeckert`) rather than spaced or hyphenated slugs. Treat the complete compact
  // name as strong URL evidence while still rejecting shared surnames.
  const compactName = fullName.replace(/\s+/g, "");
  const compactUrl = urlText.replace(/\s+/g, "");
  return compactName.length >= 6 && compactUrl.includes(compactName);
}

function structuredAuthorEvidenceContainsName(evidenceText: string, authorName: string): boolean {
  for (const line of evidenceText.split(/\r?\n/)) {
    const match = /^(meta_author|jsonld_author|byline):\s*(.+)$/i.exec(line.trim());
    if (!match?.[2]?.trim()) continue;
    for (const part of match[2].split(/\s+\|\s+/)) {
      if (normalizedTextContainsCompleteName(part, authorName)) return true;
    }
  }
  return false;
}

function summaryContainsStandaloneBylineLabel(summary: string | null | undefined, authorName: string): boolean {
  if (!summary) return false;
  const cleanAuthor = authorName.trim();
  const normalizedTarget = normalizeAuthorEvidenceText(cleanAuthor);
  if (!cleanAuthor || !normalizedTarget) return false;
  const mediaCreditBeforeNameRe = /\b(?:photo|photograph|photography|illustration|image|video|credit)s?\b/i;
  for (const line of summary.split(/\r?\n/)) {
    const match = /^\s*byline:\s*([^.;!?]+)\s*$/i.exec(line.trim());
    if (!match?.[1]) continue;
    for (const part of match[1].split(/\s+\|\s+/)) {
      if (!normalizedTextContainsCompleteName(part, cleanAuthor)) continue;
      const normalizedPart = normalizeAuthorEvidenceText(part);
      const targetIndex = normalizedPart.indexOf(normalizedTarget);
      if (targetIndex < 0) continue;
      const beforeTarget = normalizedPart.slice(0, targetIndex).trim();
      const afterTarget = normalizedPart.slice(targetIndex + normalizedTarget.length).trim();
      if (
        mediaCreditBeforeNameRe.test(beforeTarget) ||
        /\b(?:edited|editor|editing)\b/.test(beforeTarget) ||
        /^(?:photo|photograph|photography|illustration|image|video|credit)s?\b/.test(afterTarget) ||
        /^(?:edited|editor|editing)\b/.test(afterTarget)
      ) {
        continue;
      }
      const hasByBeforeTarget = /(?:^| )by(?: |$)/.test(beforeTarget);
      const byIsWriterPrefix = /^(?:written )?by(?: |$)/.test(beforeTarget);
      if (!hasByBeforeTarget || byIsWriterPrefix) return true;
    }
  }
  return false;
}

function containsLabeledName(text: string, name: string, labels: string[]): boolean {
  if (!name) return false;
  const words = ` ${text} `;
  return labels.some(label => words.includes(` ${label} ${name} `));
}

const AUTHOR_ROLES = ["interview with", "podcast with", "conversation with", "featuring"];

export function hasExplicitAuthorAttribution(
  article: Pick<FirecrawlAuthorArticle, "title" | "url" | "summary" | "author_name" | "page_evidence">,
  authorName: string
): boolean {
  const cleanAuthor = authorName.trim();
  if (!cleanAuthor) return false;
  if (
    article.author_name &&
    normalizedTextContainsCompleteName(article.author_name, cleanAuthor)
  ) {
    return true;
  }

  const normalizedName = normalizeAuthorEvidenceText(cleanAuthor);
  if (!normalizedName) return false;
  const evidenceText = [article.title, article.summary, article.page_evidence]
    .filter(Boolean)
    .join("\n");
  const normalizedEvidence = normalizeAuthorEvidenceText(evidenceText);
  if (!normalizedEvidence) return false;
  const structuredEvidenceText = article.page_evidence || "";
  const normalizedStructuredEvidence = normalizeAuthorEvidenceText(structuredEvidenceText);

  // Structured/page-level evidence is deterministic when it names the target author.
  // Bare search snippets such as "Capitalism: A Global History, by Sven Beckert"
  // often describe the reviewed book rather than the page byline, so they are not enough.
  if (
    structuredAuthorEvidenceContainsName(structuredEvidenceText, cleanAuthor) ||
    summaryContainsStandaloneBylineLabel(article.summary, cleanAuthor) ||
    containsLabeledName(normalizedStructuredEvidence, normalizedName, ["meta author", "jsonld author", "byline"]) ||
    containsLabeledName(normalizedEvidence, normalizedName, AUTHOR_ROLES)
  ) {
    return true;
  }

  const rawEvidence = evidenceText.toLowerCase();
  // A JavaScript word boundary splits before accented suffixes and misses CJK endings.
  const nameChar = "[\\p{L}\\p{M}\\p{N}]";
  const escapedName = `(?<!${nameChar})${escapeRegExpText(cleanAuthor)}(?!${nameChar})`;
  const lineStartByline = new RegExp(`^\\s*(?:by|written by)\\s+${escapedName}`, "iu");
  if (evidenceText.split(/\r?\n/).some((line) => lineStartByline.test(line))) return true;
  const roleBeforeName = new RegExp(`\\b(?:interview with|featuring|podcast with|conversation with)\\b[^.\\n]{0,60}${escapedName}`, "iu");
  const episodeContextBeforeName = new RegExp(`\\b(?:podcast|episode|interview|conversation|guest)\\b[^.\\n]{0,80}\\bwith\\b[^.\\n]{0,60}${escapedName}`, "iu");
  const guestBeforeName = new RegExp(`\\bguest\\b[^.\\n]{0,30}${escapedName}`, "iu");
  if (roleBeforeName.test(rawEvidence) || episodeContextBeforeName.test(rawEvidence) || guestBeforeName.test(rawEvidence)) return true;

  // URL slugs are only weak retrieval hints. In particular, publisher review URLs such as
  // `empire-of-cotton-by-sven-beckert` encode the reviewed book's author, not the article
  // byline, so a path match must never be deterministic authorship evidence.
  return false;
}

function normalizedTextContainsCompleteName(value: string, authorName: string): boolean {
  const normalizedName = normalizeAuthorEvidenceText(authorName);
  const normalizedValue = normalizeAuthorEvidenceText(value);
  if (!normalizedName || !normalizedValue) return false;
  return ` ${normalizedValue} `.includes(` ${normalizedName} `);
}

type StructuredAuthorEvidenceAssessment = "none" | "supportive" | "mixed" | "conflict";

function isLikelyAttributionUrl(value: string): boolean {
  return /^https?:\/\//i.test(value) || /^[a-z0-9.-]+\.[a-z]{2,}(?:\/|$)/i.test(value);
}

function assessStructuredAuthorEvidence(
  article: Pick<FirecrawlAuthorArticle, "page_evidence">,
  authorName: string
): StructuredAuthorEvidenceAssessment {
  const cleanAuthor = authorName.trim();
  const evidence = article.page_evidence || "";
  if (!cleanAuthor || !evidence) return "none";
  const strongValues: string[] = [];
  const weakValues: string[] = [];
  for (const line of evidence.split(/\r?\n/)) {
    const match = /^(meta_author|jsonld_author|byline):\s*(.+)$/i.exec(line.trim());
    if (!match?.[2]?.trim()) continue;
    const kind = match[1].toLowerCase();
    const value = match[2].trim();
    if (kind === "byline") {
      weakValues.push(value);
    } else {
      for (const part of value.split(/\s+\|\s+/)) {
        if (part.trim() && !isLikelyAttributionUrl(part.trim())) strongValues.push(part.trim());
      }
    }
  }
  if (strongValues.length === 0) return "none";
  if (strongValues.some((value) => normalizedTextContainsCompleteName(value, cleanAuthor))) return "supportive";
  const normalizedEvidence = normalizeAuthorEvidenceText(evidence);
  const normalizedName = normalizeAuthorEvidenceText(cleanAuthor);
  const hasRoleEvidence = containsLabeledName(normalizedEvidence, normalizedName, AUTHOR_ROLES);
  if (weakValues.some((value) => normalizedTextContainsCompleteName(value, cleanAuthor)) || hasRoleEvidence) {
    return "mixed";
  }
  return "conflict";
}

/**
 * Fail closed when a fetched page exposes strong structured authorship metadata that does
 * not contain the target author. Weaker byline or guest-role evidence makes the result
 * mixed rather than destructive: it must go to Jev/remain unevaluated instead of being
 * either pre-accepted or deleted.
 */
export function hasConflictingStructuredAuthorEvidence(
  article: Pick<FirecrawlAuthorArticle, "page_evidence">,
  authorName: string
): boolean {
  return assessStructuredAuthorEvidence(article, authorName) === "conflict";
}

export function hasMixedStructuredAuthorEvidence(
  article: Pick<FirecrawlAuthorArticle, "page_evidence">,
  authorName: string
): boolean {
  return assessStructuredAuthorEvidence(article, authorName) === "mixed";
}

function isBibliographyIndexPathname(pathname: string): boolean {
  return /(?:^|\/)(?:publications|bibliography|writing|articles)\/?$/i.test(pathname);
}

function isProfilePageCandidate(url: string, authorName: string, title?: string | null): boolean {
  const host = extractDomainFromUrl(url);
  if (!host || isChromeOrHelpdeskHost(host)) return false;
  if (FEED_URL_HINT_RE.test(url)) return false;
  if (/\/index\/contributors?(?:\/|$)/i.test(url)) return false;
  try {
    const parsed = new URL(url);
    if (hasStaticAssetExtension(parsed.pathname)) return false;
    if (isRetailOrBookstoreCatalogUrl(parsed)) return false;
  } catch {
    return false;
  }

  const normAuthorTokens = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9\u4e00-\u9fff\s]+/g, " ")
    .split(/\s+/)
    .filter((t) => t.length >= 3);

  const lowerUrl = url.toLowerCase();
  const lowerTitle = (title || "").toLowerCase();
  const matchesAuthorToken =
    normAuthorTokens.length === 0 ||
    normAuthorTokens.some((tok) => lowerUrl.includes(tok) || lowerTitle.includes(tok));

  // University/author bibliography index pages are authoritative discovery sources even
  // though they are not conventional `/author/<name>` profiles. Check them before the
  // generic `/people/<slug>` profile heuristic so a shared surname nested under `/people`
  // cannot bypass complete-name verification.
  try {
    const pathname = new URL(url).pathname.toLowerCase();
    if (isBibliographyIndexPathname(pathname)) {
      // A bibliography/publications index is authoritative only when the complete author
      // name is visible in the title or URL. A shared surname (or a generic index title)
      // is not enough to trust every unbylined link on that page as this writer's work.
      return hasCompleteAuthorNameEvidence(authorName, url, title);
    }
  } catch {
    return false;
  }
  if (PROFILE_URL_SEGMENT_RE.test(url)) {
    return matchesAuthorToken;
  }
  const slug = authorName
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/['\u2019]/g, "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  const compact = authorName.trim().toLowerCase().replace(/[^a-z0-9]+/g, "");
  if (slug.length >= 5) {
    try {
      const parsed = new URL(url);
      const parsedHost = parsed.hostname.toLowerCase().replace(/^www\./, "");
      const path = parsed.pathname.toLowerCase().replace(/\/+$/, "");
      if (path.endsWith(`/${slug}`) || path.includes(`/${slug}/`)) {
        return true;
      }
      if (compact.length >= 6 && (path.endsWith(`/${compact}`) || path.includes(`/${compact}/`))) {
        return true;
      }
      // Substack or personal site root matching author name
      if (path === "" || path === "/") {
        const stem = parsedHost.split(".")[0]?.replace(/[^a-z0-9]/g, "") || "";
        if (compact.length >= 6 && (stem === compact || (NEWSLETTER_PLATFORM_SUFFIXES.some((s) => parsedHost.endsWith(s)) && stem.includes(compact)))) {
          return true;
        }
      }
    } catch {
      // ignore
    }
  }
  return false;
}

function isArticleOwnedByAuthor(
  article: FirecrawlAuthorArticle,
  input: Pick<FirecrawlAuthorEnrichmentInput, "authorName" | "domain" | "isPersonalSite" | "handle">
): boolean {
  if (
    !isCleanAuthorWorkItem(article, {
      authorName: input.authorName,
      isPersonalSite: input.isPersonalSite,
    })
  ) {
    return false;
  }

  const artHost = extractDomainFromUrl(article.url);
  if (!artHost) return false;
  const cleanDomain = input.domain.toLowerCase().replace(/^www\./, "");

  // On a verified personal site, same-domain articles belong to this author
  if (input.isPersonalSite && (artHost === cleanDomain || artHost.endsWith(`.${cleanDomain}`))) {
    if (article.author_name && input.authorName && !namesRoughlyMatch(input.authorName, article.author_name)) {
      return false;
    }
    return true;
  }

  // On X / Twitter, strictly require handle match in URL path
  if (artHost === "x.com" || artHost === "twitter.com") {
    const cleanHandle = (input.handle || "").trim().toLowerCase().replace(/^@+/, "");
    if (!cleanHandle) return false;
    try {
      const p = new URL(article.url);
      const segs = p.pathname.toLowerCase().split("/").filter(Boolean);
      return segs[0] === cleanHandle && (segs[1] === "status" || segs[1] === "article");
    } catch {
      return false;
    }
  }

  // On multi-author sites, reject articles explicitly attributed to a different writer
  if (article.author_name && input.authorName) {
    return namesRoughlyMatch(input.authorName, article.author_name);
  }
  return true;
}

/**
 * Lightweight single-request batched TypeSafe Jev (`typesafe/jev-1.14.0`) attribution check
 * ONLY for uncertain cross-web Search results (articles/podcasts from domains NOT scraped via
 * an official author profile page).
 *
 * - Official profile-page articles & same_as personal sites NEVER call this (0 Jev calls).
 * - Batches up to 10 candidates into ONE single `callJevSystemOne` request (~50ms / ~$0.00008).
 * - When Jev is unconfigured or fails, falls back cleanly to deterministic ownership checks.
 */
function escapeRegExpText(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function decodeBasicHtmlEntities(value: string): string {
  return value
    .replace(/&quot;/g, '"')
    .replace(/&#039;|&#39;|&apos;/g, "'")
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n) || 0));
}

function parseHtmlAttribute(tag: string, attr: string): string | null {
  const re = new RegExp(`${attr}\\s*=\\s*(["'])(.*?)\\1`, "is");
  const match = re.exec(tag);
  return match?.[2] ? decodeBasicHtmlEntities(match[2]).trim() : null;
}

function stripHtmlForEvidence(value: string): string {
  return decodeBasicHtmlEntities(value.replace(/<script\b[\s\S]*?<\/script>/gi, " ").replace(/<style\b[\s\S]*?<\/style>/gi, " ").replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}

function jsonLdTypeIsEditorialArticle(typeValue: unknown): boolean {
  const types = Array.isArray(typeValue) ? typeValue : [typeValue];
  return types.some((item) => {
    if (typeof item !== "string") return false;
    const clean = item.toLowerCase();
    return (
      clean === "article" ||
      clean === "newsarticle" ||
      clean === "blogposting" ||
      clean === "scholarlyarticle" ||
      clean === "report" ||
      clean === "reviewarticle"
    );
  });
}

type JsonLdArticleEntity = {
  authors: string[];
  identityUrls: string[];
};

function collectJsonLdUrlValues(value: unknown, out: Set<string>, baseUrl?: string): void {
  const items = Array.isArray(value) ? value : [value];
  for (const item of items.slice(0, 8)) {
    if (typeof item === "string") {
      const clean = sanitizeHttpUrl(item, baseUrl);
      if (clean) out.add(clean);
    } else if (item && typeof item === "object") {
      const obj = item as Record<string, unknown>;
      for (const key of ["url", "@id"]) {
        if (typeof obj[key] === "string") {
          const clean = sanitizeHttpUrl(obj[key], baseUrl);
          if (clean) out.add(clean);
        }
      }
    }
  }
}

function collectJsonLdArticleEntities(
  value: unknown,
  out: JsonLdArticleEntity[],
  depth = 0,
  pageUrl?: string
): void {
  if (depth > 6 || value === null || value === undefined) return;
  if (Array.isArray(value)) {
    for (const item of value.slice(0, 20)) collectJsonLdArticleEntities(item, out, depth + 1, pageUrl);
    return;
  }
  if (typeof value !== "object") return;
  const obj = value as Record<string, unknown>;

  // Only bylines attached to the candidate editorial Article-like entity are evidence. Related
  // articles in the same graph are not the candidate's byline, even when they are Article nodes.
  if (jsonLdTypeIsEditorialArticle(obj["@type"])) {
    const authors = new Set<string>();
    for (const key of ["author", "creator"]) {
      const authorValue = obj[key];
      const authorItems = Array.isArray(authorValue) ? authorValue : [authorValue];
      for (const item of authorItems.slice(0, 8)) {
        if (typeof item === "string") {
          const clean = sanitizeText(item, 160);
          if (clean) authors.add(clean);
        } else if (item && typeof item === "object") {
          const name = sanitizeText((item as Record<string, unknown>).name, 160);
          if (name) authors.add(name);
        }
      }
    }
    const identityUrls = new Set<string>();
    for (const key of ["url", "@id", "mainEntityOfPage"]) {
      collectJsonLdUrlValues(obj[key], identityUrls, pageUrl);
    }
    out.push({ authors: Array.from(authors).slice(0, 4), identityUrls: Array.from(identityUrls).slice(0, 8) });
  }

  // `itemListElement` commonly carries related/recommended articles on article pages, so it is
  // deliberately not authorship evidence for the candidate page itself.
  for (const key of ["@graph", "mainEntity"]) {
    if (obj[key]) collectJsonLdArticleEntities(obj[key], out, depth + 1, pageUrl);
  }
}

function canonicalizeArticleVariantIdentityUrl(rawUrl: string): string | null {
  const canonical = canonicalizeFirecrawlUrl(rawUrl);
  if (!canonical) return null;
  try {
    const parsed = new URL(canonical);
    for (const key of ["amp", "output", "print", "printable"]) {
      const value = (parsed.searchParams.get(key) || "").toLowerCase();
      if (["", "1", "true", "yes"].includes(value)) parsed.searchParams.delete(key);
    }
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length > 1 && ["print", "amp", "printer-friendly"].includes(segments[0] || "")) {
      segments.shift();
    }
    if (segments.length > 1 && ["print", "amp"].includes(segments[segments.length - 1] || "")) {
      segments.pop();
    }
    parsed.pathname = `/${segments.join("/")}`;
    return canonicalizeFirecrawlUrl(parsed.toString());
  } catch {
    return canonical;
  }
}

function extractJsonLdAuthorNames(html: string, pageUrl?: string): string[] {
  const entities: JsonLdArticleEntity[] = [];
  let count = 0;
  for (const match of html.matchAll(/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    count += 1;
    if (count > 12) break;
    const raw = decodeBasicHtmlEntities((match[1] || "").trim());
    if (!raw || raw.length > 120_000) continue;
    try {
      collectJsonLdArticleEntities(JSON.parse(raw), entities, 0, pageUrl);
    } catch {
      // Malformed publisher JSON-LD is evidence absence, not a negative verdict.
    }
    if (entities.length >= 8) break;
  }
  if (!entities.length) return [];

  const exactTargetKey = pageUrl ? canonicalizeFirecrawlUrl(pageUrl) : null;
  const variantTargetKey = pageUrl ? canonicalizeArticleVariantIdentityUrl(pageUrl) : null;
  const exactMatchingEntities = exactTargetKey
    ? entities.filter((entity) =>
        entity.identityUrls.some((identityUrl) => canonicalizeFirecrawlUrl(identityUrl) === exactTargetKey)
      )
    : [];
  const matchingEntities = exactMatchingEntities.length
    ? exactMatchingEntities
    : variantTargetKey
      ? entities.filter((entity) =>
          entity.identityUrls.some((identityUrl) => canonicalizeArticleVariantIdentityUrl(identityUrl) === variantTargetKey)
        )
      : [];
  const mergedMatchingAuthors: string[] = [];
  for (const entity of matchingEntities) {
    for (const author of entity.authors) {
      if (!mergedMatchingAuthors.includes(author)) mergedMatchingAuthors.push(author);
    }
  }
  if (mergedMatchingAuthors.length > 0) return mergedMatchingAuthors.slice(0, 4);

  // Publishers sometimes split one article across adjacent JSON-LD nodes: one carries the page
  // identity and another carries the byline. A sibling byline is usable only when that sibling
  // does not identify a different article URL; otherwise a related/recommended article's writer
  // would become proof of authorship for this page.
  const compatibleBylineEntity = entities.find((entity) => {
    if (entity.authors.length === 0) return false;
    if (!variantTargetKey || entity.identityUrls.length === 0) return true;
    const exactMatch = entity.identityUrls.some((identityUrl) => canonicalizeFirecrawlUrl(identityUrl) === exactTargetKey);
    if (exactMatch) return true;
    if (exactMatchingEntities.length > 0) return false;
    return entity.identityUrls.some((identityUrl) => canonicalizeArticleVariantIdentityUrl(identityUrl) === variantTargetKey);
  });
  return (compatibleBylineEntity?.authors || []).slice(0, 4);
}

function extractAttributionEvidenceFromHtml(html: string, authorName: string, pageUrl?: string): string {
  const limited = html.slice(0, 450_000);
  let pageTitle: string | null = null;
  const titleMatch = /<title[^>]*>([\s\S]*?)<\/title>/i.exec(limited);
  if (titleMatch?.[1]) pageTitle = stripHtmlForEvidence(titleMatch[1]).slice(0, 220) || null;

  const metaAuthors: string[] = [];
  let metaDescription: string | null = null;
  for (const match of limited.matchAll(/<meta\b[^>]*>/gi)) {
    const tag = match[0];
    const key = (parseHtmlAttribute(tag, "name") || parseHtmlAttribute(tag, "property") || "").toLowerCase();
    const content = parseHtmlAttribute(tag, "content");
    if (!key || !content) continue;
    if ((key === "author" || key === "article:author" || key === "parsely-author") && metaAuthors.length < 4) {
      metaAuthors.push(content.slice(0, 240));
    }
    if (!metaDescription && (key === "description" || key === "og:description" || key === "twitter:description")) {
      metaDescription = content.slice(0, 420);
    }
    if (metaAuthors.length >= 4 && metaDescription) break;
  }

  const jsonLdAuthors = extractJsonLdAuthorNames(limited, pageUrl);

  const contexts: string[] = [];
  const cleanAuthor = authorName.trim();
  if (cleanAuthor) {
    const re = new RegExp(escapeRegExpText(cleanAuthor), "gi");
    for (const match of limited.matchAll(re)) {
      const idx = match.index ?? 0;
      const context = stripHtmlForEvidence(limited.slice(Math.max(0, idx - 220), idx + cleanAuthor.length + 260));
      if (context && !contexts.includes(context)) contexts.push(context.slice(0, 420));
      if (contexts.length >= 2) break;
    }
  }

  return [
    `exact_author_name_found: ${contexts.length > 0 ? "yes" : "no"}`,
    pageTitle ? `page_title: ${pageTitle}` : null,
    metaAuthors.length ? `meta_author: ${metaAuthors.join(" | ")}` : null,
    jsonLdAuthors.length ? `jsonld_author: ${jsonLdAuthors.join(" | ")}` : null,
    metaDescription ? `meta_description: ${metaDescription}` : null,
    contexts.length ? `author_contexts: ${contexts.join(" | ")}` : null,
  ].filter(Boolean).join("\n").slice(0, 1400);
}

const MAX_ATTRIBUTION_HTML_BYTES = 192 * 1024;

async function readResponseTextBounded(
  res: Response,
  maxBytes = MAX_ATTRIBUTION_HTML_BYTES
): Promise<{ text: string; truncated: boolean }> {
  if (!res.body) return { text: "", truncated: false };
  const declaredLength = Number.parseInt(res.headers.get("content-length") || "", 10);
  let truncated = Number.isFinite(declaredLength) && declaredLength > maxBytes;
  const reader = res.body.getReader();
  const decoder = new TextDecoder();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (total < maxBytes) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      const remaining = maxBytes - total;
      chunks.push(value.byteLength > remaining ? value.slice(0, remaining) : value);
      total += Math.min(value.byteLength, remaining);
      if (value.byteLength > remaining) truncated = true;
      if (value.byteLength > remaining || total >= maxBytes) {
        if (!(Number.isFinite(declaredLength) && declaredLength > 0 && declaredLength <= maxBytes)) {
          truncated = true;
        }
        await reader.cancel().catch(() => {});
        break;
      }
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { text: decoder.decode(bytes), truncated };
}

async function fetchAttributionPageEvidenceDetailed(
  url: string,
  authorName: string,
  timeoutMs = 2_800
): Promise<{ evidence: string | null; retryableWithFirecrawl: boolean }> {
  const unavailable = (retryableWithFirecrawl: boolean) => ({ evidence: null, retryableWithFirecrawl });
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    let currentUrl = url;
    for (let hop = 0; hop < 4; hop += 1) {
      const validated = validateSafePublicHttpUrl(currentUrl);
      if (!validated.ok) return unavailable(false);
      const res = await authorFetch(validated.url.toString(), {
        signal: controller.signal,
        redirect: "manual",
        headers: {
          "User-Agent": "ReaderPod/1.0 (+https://getreaderpod.app)",
          Accept: "text/html,application/xhtml+xml",
        },
      });
      if (res.status >= 300 && res.status < 400) {
        const location = res.headers.get("location");
        await res.body?.cancel().catch(() => {});
        if (!location) return unavailable(false);
        const redirected = validateSafePublicHttpUrl(location, validated.url.toString());
        if (!redirected.ok) return unavailable(false);
        currentUrl = redirected.url.toString();
        continue;
      }
      if (!res.ok) {
        return unavailable(
          res.status === 401 ||
            res.status === 403 ||
            res.status === 408 ||
            res.status === 409 ||
            res.status === 425 ||
            res.status === 429 ||
            res.status >= 500
        );
      }
      const contentType = res.headers.get("content-type") || "";
      if (contentType && !/html|xml|text\//i.test(contentType)) return unavailable(false);
      const bounded = await readResponseTextBounded(res);
      if (!bounded.text) return unavailable(true);
      const evidence = extractAttributionEvidenceFromHtml(bounded.text, authorName, currentUrl);
      if (!evidence) return unavailable(true);
      // A truncated page can hide the byline. Trust positive explicit evidence found inside
      // the bounded prefix, but otherwise treat the page as unavailable rather than letting
      // an incomplete scan become negative evidence in destructive legacy repairs.
      if (
        bounded.truncated &&
        !hasExplicitAuthorAttribution(
          { title: "", url, summary: null, author_name: null, page_evidence: evidence },
          authorName
        )
      ) {
        return unavailable(true);
      }
      return { evidence, retryableWithFirecrawl: false };
    }
    return unavailable(false);
  } catch {
    return unavailable(true);
  } finally {
    clearTimeout(timer);
  }
}

function extractFirecrawlAttributionEvidence(
  dataObj: Record<string, unknown> | null | undefined,
  authorName: string,
  pageUrl?: string
): string | null {
  if (!dataObj) return null;
  const rawHtml = typeof dataObj.rawHtml === "string"
    ? dataObj.rawHtml
    : typeof dataObj.raw_html === "string"
      ? dataObj.raw_html
      : typeof dataObj.html === "string"
        ? dataObj.html
        : null;
  if (rawHtml) {
    const evidence = extractAttributionEvidenceFromHtml(rawHtml, authorName, pageUrl);
    if (evidence) return evidence;
  }

  const metadata = (dataObj.metadata || {}) as Record<string, unknown>;
  const evidenceParts: string[] = [];
  const metaAuthor = sanitizeText(
    metadata.author ?? metadata["article:author"] ?? metadata["parsely-author"] ?? metadata.byline,
    160
  );
  if (metaAuthor) evidenceParts.push(`meta_author: ${metaAuthor}`);

  const markdown = typeof dataObj.markdown === "string" ? dataObj.markdown : "";
  let immediateByline: string | null = null;
  if (markdown) {
    immediateByline = extractImmediateItemAuthorByline(markdown, authorName);
    if (immediateByline) evidenceParts.push(`byline: ${immediateByline}`);
  }
  // Firecrawl's main-content markdown can omit publisher bylines even when the full article is
  // available. A byline-free preview is therefore incomplete evidence, not negative evidence:
  // only explicit metadata or an exact byline may replace the unavailable direct fetch.
  if (!metaAuthor && !immediateByline) return null;
  if (markdown) {
    evidenceParts.push(`firecrawl_markdown: ${markdown.split(/\r?\n/).slice(0, 5).join("\n").slice(0, 1200)}`);
  }
  return evidenceParts.join("\n");
}

async function fetchFirecrawlAttributionPageEvidence(
  env: FirecrawlEnv | undefined,
  url: string,
  authorName: string
): Promise<string | null> {
  const transport = resolveFirecrawlTransport(env);
  if (transport.mode === "unconfigured") return null;
  const validated = validateSafePublicHttpUrl(url);
  if (!validated.ok) return null;
  const res = await firecrawlFetchJson(transport, "/scrape", {
    method: "POST",
    body: {
      url: validated.url.toString(),
      formats: ["markdown"],
      onlyMainContent: true,
    },
    timeoutMs: 6_000,
    action: "authors:firecrawl_attribution_scrape",
  });
  if (!res.ok || !res.data) return null;
  const dataObj = (res.data.data || {}) as Record<string, unknown>;
  const metadata = (dataObj.metadata || {}) as Record<string, unknown>;
  const status = Number(metadata.statusCode ?? metadata.status_code ?? metadata.status);
  if (Number.isFinite(status) && status >= 400) return null;
  return extractFirecrawlAttributionEvidence(dataObj, authorName, url);
}

const MAX_ATTRIBUTION_EVIDENCE_FETCHES = 30;
const ATTRIBUTION_EVIDENCE_CONCURRENCY = 5;

async function attachCandidatePageEvidence(
  candidates: FirecrawlAuthorArticle[],
  authorName: string,
  env?: FirecrawlEnv,
  firecrawlEvidenceScrapeLimit: number = 2
): Promise<FirecrawlAuthorArticle[]> {
  const out = [...candidates];
  const indexes = candidates
    .map((candidate, index) => ({ candidate, index }))
    .filter(({ candidate, index }) => index < MAX_ATTRIBUTION_EVIDENCE_FETCHES && !hasExplicitAuthorAttribution(candidate, authorName))
    .map(({ index }) => index);
  for (let offset = 0; offset < indexes.length; offset += ATTRIBUTION_EVIDENCE_CONCURRENCY) {
    const batchIndexes = indexes.slice(offset, offset + ATTRIBUTION_EVIDENCE_CONCURRENCY);
    const evidence = await Promise.all(
      batchIndexes.map((index) => fetchAttributionPageEvidenceDetailed(candidates[index].url, authorName))
    );
    for (let i = 0; i < batchIndexes.length; i += 1) {
      const pageEvidence = evidence[i].evidence;
      if (pageEvidence) {
        out[batchIndexes[i]] = { ...out[batchIndexes[i]], page_evidence: pageEvidence, page_evidence_fetch_failed: false };
      } else {
        out[batchIndexes[i]] = {
          ...out[batchIndexes[i]],
          page_evidence_fetch_failed: true,
          firecrawl_evidence_retryable: evidence[i].retryableWithFirecrawl,
        };
      }
    }
  }

  // Direct evidence fetches are free but publisher bot protection often blocks them. Spend a
  // small, selective scrape budget only on the first few unresolved editorial candidates; this
  // follows Firecrawl's selective follow-up extraction model instead of hydrating every result.
  let firecrawlEvidenceAttempts = 0;
  for (const index of indexes) {
    if (firecrawlEvidenceAttempts >= firecrawlEvidenceScrapeLimit) break;
    if (!out[index]?.page_evidence_fetch_failed || out[index]?.firecrawl_evidence_retryable !== true) continue;
    firecrawlEvidenceAttempts += 1;
    const pageEvidence = await fetchFirecrawlAttributionPageEvidence(env, candidates[index].url, authorName);
    if (pageEvidence) {
      out[index] = { ...out[index], page_evidence: pageEvidence, page_evidence_fetch_failed: false };
    }
  }
  return out;
}

/**
 * Batched TypeSafe Jev (`typesafe/jev-1.14.0`) attribution check for uncertain cross-web
 * candidates and for legacy registry rows whose provenance predates strict attribution.
 * Candidates are chunked in groups of 10 so recall does not silently stop at the first batch;
 * when page evidence fetching is enabled, direct article-page metadata/name contexts are included
 * in the state so topic overlap alone cannot pass as authorship.
 */
export async function verifyCrossWebCandidatesWithJev(
  env: FirecrawlEnv | undefined,
  inputCandidates: FirecrawlAuthorArticle[],
  context: {
    authorName: string;
    primaryDomain: string;
    bio?: string | null;
    knownTitles?: string[];
  },
  options?: {
    unattributedFallback?: "keep" | "reject";
    fetchPageEvidence?: boolean;
    /** Destructive legacy repairs must not treat unavailable evidence as proof of non-authorship. */
    preserveUnavailableEvidence?: boolean;
    /** Paid Firecrawl fallback budget for publisher-blocked evidence pages in this verification batch. */
    firecrawlEvidenceScrapeLimit?: number;
  }
): Promise<JevCrossWebVerificationResult> {
  const emptyResult = {
    usedJev: false,
    verifiedCount: 0,
    accepted: [],
    rejectedCount: 0,
    unevaluated: [],
    incomplete: false,
  } satisfies JevCrossWebVerificationResult;
  if (inputCandidates.length === 0) return emptyResult;

  // Exact structured/byline evidence already present on the candidate is deterministic proof
  // and does not need either a page fetch or a paid model call.
  const preAccepted: FirecrawlAuthorArticle[] = [];
  const uncertainInput: FirecrawlAuthorArticle[] = [];
  let preRejectedCount = 0;
  for (const candidate of inputCandidates) {
    if (
      hasConflictingStructuredAuthorEvidence(candidate, context.authorName) ||
      isMentionBriefingAboutAuthor(candidate.title, context.authorName) ||
      isBookReviewAboutAuthor(candidate.title, context.authorName)
    ) {
      preRejectedCount += 1;
    } else if (
      hasExplicitAuthorAttribution(candidate, context.authorName) &&
      !hasMixedStructuredAuthorEvidence(candidate, context.authorName)
    ) {
      preAccepted.push(candidate);
    } else {
      uncertainInput.push(candidate);
    }
  }

  // Page-evidence fetching is bounded. Candidates beyond the budget are unevaluated rather
  // than falsely rejected: destructive legacy migrations must preserve them for a later pass.
  const evidenceCandidates = options?.fetchPageEvidence
    ? uncertainInput.slice(0, MAX_ATTRIBUTION_EVIDENCE_FETCHES)
    : uncertainInput;
  const unevaluated: FirecrawlAuthorArticle[] = options?.fetchPageEvidence
    ? uncertainInput.slice(MAX_ATTRIBUTION_EVIDENCE_FETCHES)
    : [];
  const enrichedCandidates = options?.fetchPageEvidence
    ? await attachCandidatePageEvidence(
        evidenceCandidates,
        context.authorName,
        env,
        options?.firecrawlEvidenceScrapeLimit ?? 2
      )
    : evidenceCandidates;

  const candidates: FirecrawlAuthorArticle[] = [];
  for (const candidate of enrichedCandidates) {
    if (hasConflictingStructuredAuthorEvidence(candidate, context.authorName)) {
      preRejectedCount += 1;
    } else if (
      hasExplicitAuthorAttribution(candidate, context.authorName) &&
      !hasMixedStructuredAuthorEvidence(candidate, context.authorName)
    ) {
      preAccepted.push(candidate);
    } else {
      candidates.push(candidate);
    }
  }

  const fallbackFor = (items: FirecrawlAuthorArticle[]): JevCrossWebVerificationResult => {
    const kept: FirecrawlAuthorArticle[] = [];
    const fallbackUnevaluated: FirecrawlAuthorArticle[] = [];
    let rejected = 0;
    for (const c of items) {
      if (
        hasConflictingStructuredAuthorEvidence(c, context.authorName) ||
        isMentionBriefingAboutAuthor(c.title, context.authorName)
      ) {
        rejected += 1;
        continue;
      }
      if (hasMixedStructuredAuthorEvidence(c, context.authorName)) {
        unevaluated.push(c);
        fallbackUnevaluated.push(c);
        continue;
      }
      // `unattributedFallback: "reject"` is not permission to invent a negative verdict when
      // Jev is unavailable. Only deterministic conflicts above may reject without the model;
      // missing/blocked evidence remains unevaluated so a later configured Jev pass can decide.
      if (options?.unattributedFallback !== "keep" && !hasExplicitAuthorAttribution(c, context.authorName)) {
        unevaluated.push(c);
        fallbackUnevaluated.push(c);
        continue;
      }
      kept.push(c);
    }
    // Unresolved candidates are returned as unevaluated with incomplete=true: the caller's
    // healed-set union (explicit ∪ accepted ∪ unevaluated) preserves them for a later
    // configured pass. Returning unevaluated:[] here silently DROPPED rows when the model
    // was unavailable — a destructive false-negative, exactly what the invariant forbids.
    return { usedJev: false, verifiedCount: 0, accepted: kept, rejectedCount: rejected, unevaluated: fallbackUnevaluated, incomplete: fallbackUnevaluated.length > 0 };
  };

  const finish = (
    accepted: FirecrawlAuthorArticle[],
    rejectedCount: number,
    verifiedCount: number,
    usedJev: boolean
  ): JevCrossWebVerificationResult => ({
    usedJev,
    verifiedCount,
    accepted,
    rejectedCount: preRejectedCount + rejectedCount,
    unevaluated,
    incomplete: unevaluated.length > 0,
  });

  if (candidates.length === 0) {
    return finish(preAccepted, 0, 0, false);
  }
  if (!isJevConfigured(env) || !context.authorName.trim()) {
    const fallback = fallbackFor(candidates);
    return finish(
      [...preAccepted, ...fallback.accepted],
      fallback.rejectedCount,
      0,
      false
    );
  }

  const accepted: FirecrawlAuthorArticle[] = [...preAccepted];
  let rejectedCount = 0;
  let verifiedCount = 0;
  let usedJev = false;

  for (let offset = 0; offset < candidates.length; offset += MAX_JEV_BATCH_CANDIDATES) {
    const batch = candidates.slice(offset, offset + MAX_JEV_BATCH_CANDIDATES);
    const candidateMap: Record<string, Record<string, unknown>> = {};
    const questions: Record<string, JevQuestion> = {};

    for (let i = 0; i < batch.length; i += 1) {
      const c = batch[i];
      const key = `c${i}`;
      candidateMap[key] = {
        title: c.title,
        url: c.url,
        source_domain: c.source_domain || extractDomainFromUrl(c.url),
        snippet: c.summary || null,
        byline: c.author_name || null,
        page_evidence: c.page_evidence || null,
        content_kind: c.content_kind || classifyFirecrawlContentKind(c.url, c.title, c.summary, c.audio_url),
      };
      questions[`${key}_authored_or_featured`] = {
        type: "noul",
        instructions: `Is \`candidates.${key}\` actually written/co-authored by, or a podcast/interview featuring, the specific person described in \`target_author\`?`,
        criteria: {
          true: "Direct evidence in the byline, metadata, page evidence, title, or snippet identifies this specific author as writer/co-author, host, interviewee, or podcast guest.",
          false: "No direct evidence identifies this specific author; the item is unrelated site-wide news, written by a namesake, only topically similar, a third-party mention/review, a contributor directory, or a utility/navigation page.",
        },
      };
    }

    const state: Record<string, unknown> = {
      target_author: {
        name: context.authorName.trim(),
        primary_domain: context.primaryDomain.trim().toLowerCase(),
        bio: context.bio ? context.bio.slice(0, 320) : null,
        known_titles: (context.knownTitles || []).slice(0, 5),
      },
      candidates: candidateMap,
    };

    const estimatedInputTokens = Math.min(3_500, 350 + batch.length * 180);
    const outcome = await callJevSystemOne(env, state, questions, {
      timeoutMs: 4_500,
      maxRetries: 0,
      estimatedInputTokens,
      action: "authors:jev_attribution_verification",
      trigger: "system_author_enrichment",
    });

    if (!outcome.ok || !outcome.response) {
      // A model/API failure is not a negative verdict. Preserve these candidates as
      // unevaluated so destructive precision healing cannot delete them without evidence.
      unevaluated.push(...batch);
      continue;
    }

    usedJev = true;
    const answers = outcome.response.answers;
    for (let i = 0; i < batch.length; i += 1) {
      const candidate = batch[i];
      const ans = answers[`c${i}_authored_or_featured`];
      if (!ans || ans.type !== "noul") {
        // A missing or malformed model verdict is not negative evidence.
        unevaluated.push(candidate);
      } else if (ans.noul >= JEV_ATTRIBUTION_THRESHOLD) {
        accepted.push(candidate);
        verifiedCount += 1;
      } else if (options?.preserveUnavailableEvidence === true && candidate.page_evidence_fetch_failed === true) {
        // A blocked/unavailable publisher page cannot prove non-authorship in a destructive repair.
        unevaluated.push(candidate);
      } else {
        rejectedCount += 1;
      }
    }
  }

  return finish(accepted, rejectedCount, verifiedCount, usedJev);
}

/**
 * Incremental bottom-scroll pagination fetcher for R2 Author Registry (`GET /v1/authors/:id/articles`).
 *
 * Takes candidate unseen archive URLs (e.g. `?page=2`, `?page=3`), strictly skips any URL already
 * recorded in `input.fetchedPageUrls` (0 duplicate Firecrawl credits!), scrapes at most `maxPages`
 * unseen pages via `/v2/scrape` (`formats: ["markdown", "links"]`, 1 credit/page, 0 Jev calls),
 * deduplicates against `input.existingArticleUrls`, and returns newly discovered articles + updated
 * `fetchedPageUrls` and `nextArchiveUrls` ledgers for R2 persistence.
 */
export async function fetchNextAuthorArchivePagesViaFirecrawl(
  env: FirecrawlEnv | undefined,
  archiveUrls: string[],
  input: FirecrawlIncrementalArchiveInput
): Promise<FirecrawlIncrementalArchiveResult> {
  const fetchedLedger = buildCanonicalUrlSet(input.fetchedPageUrls);
  const seenArticleUrls = buildCanonicalUrlSet(input.existingArticleUrls);

  if (!isFirecrawlConfigured(env)) {
    return {
      ok: false,
      usedFirecrawl: false,
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      newlyFetchedPageUrls: [],
      nextArchiveUrls: [],
      skippedAlreadyFetchedCount: 0,
      errors: ["unconfigured"],
    };
  }

  const maxPages = Math.max(1, Math.min(3, input.maxPages ?? 2));
  const maxArticles = Math.max(1, Math.min(100, input.maxArticles ?? 60));

  const targetUrls: string[] = [];
  const seenTargets = new Set<string>();
  let skippedAlreadyFetchedCount = 0;

  for (const raw of archiveUrls) {
    const clean = sanitizeHttpUrl(raw);
    if (!clean || isRetiredSubstackArchive(clean)) continue;
    const canon = canonicalizeFirecrawlUrl(clean);
    if (!canon || seenTargets.has(canon)) continue;
    seenTargets.add(canon);
    if (fetchedLedger.has(canon)) {
      skippedAlreadyFetchedCount += 1;
      continue;
    }
    targetUrls.push(clean);
    if (targetUrls.length >= maxPages) break;
  }

  if (targetUrls.length === 0) {
    return {
      ok: true,
      usedFirecrawl: false,
      articles: [],
      fetchedPageUrls: Array.from(fetchedLedger),
      newlyFetchedPageUrls: [],
      nextArchiveUrls: [],
      skippedAlreadyFetchedCount,
      errors: [],
    };
  }

  const scrapedPages = await Promise.all(
    targetUrls.map((url) =>
      firecrawlScrapeAuthor(env, url, {
        authorName: input.authorName,
        isPersonalSite: input.isPersonalSite,
        fetchedPageUrls: fetchedLedger,
        timeoutMs: input.timeoutMs ?? PROFILE_SCRAPE_TIMEOUT_MS,
      })
    )
  );

  const newlyFetchedPageUrls: string[] = [];
  const articles: FirecrawlAuthorArticle[] = [];
  const nextArchiveMap = new Map<string, string>();
  const errors: string[] = [];

  for (let i = 0; i < targetUrls.length; i += 1) {
    const requestedUrl = targetUrls[i];
    const reqCanon = canonicalizeFirecrawlUrl(requestedUrl);
    if (reqCanon && !fetchedLedger.has(reqCanon)) {
      fetchedLedger.add(reqCanon);
      newlyFetchedPageUrls.push(reqCanon);
    }

    const page = scrapedPages[i];
    if (!page || !page.ok) {
      if (page?.error) errors.push(`scrape:${page.error}`);
      continue;
    }

    const resolvedCanon = canonicalizeFirecrawlUrl(page.url);
    if (resolvedCanon && !fetchedLedger.has(resolvedCanon)) {
      fetchedLedger.add(resolvedCanon);
      newlyFetchedPageUrls.push(resolvedCanon);
    }

    for (const art of page.articles) {
      if (articles.length >= maxArticles) break;
      if (!isArticleOwnedByAuthor(art, input)) continue;
      const artCanon = canonicalizeFirecrawlUrl(art.url);
      if (!artCanon || seenArticleUrls.has(artCanon)) continue;
      seenArticleUrls.add(artCanon);
      articles.push(art);
    }

    for (const nextUrl of page.next_archive_urls || []) {
      const nextCanon = canonicalizeFirecrawlUrl(nextUrl);
      if (!nextCanon || fetchedLedger.has(nextCanon) || nextArchiveMap.has(nextCanon)) continue;
      nextArchiveMap.set(nextCanon, nextUrl);
    }
  }

  return {
    ok: errors.length === 0 || articles.length > 0,
    usedFirecrawl: true,
    articles,
    fetchedPageUrls: Array.from(fetchedLedger),
    newlyFetchedPageUrls,
    nextArchiveUrls: sortArchivePaginationUrls(Array.from(nextArchiveMap.values())).slice(0, 25),
    skippedAlreadyFetchedCount,
    errors,
  };
}

/**
 * High-level Layer 2 Firecrawl Cloud v2 Strategy A fallback orchestrator.
 * Invoked ONLY when Layer 1 failed or returned insufficient data (missing avatar OR < 20 articles).
 */
export async function enrichAuthorViaFirecrawl(
  input: FirecrawlAuthorEnrichmentInput,
  env?: FirecrawlEnv
): Promise<FirecrawlAuthorEnrichmentResult> {
  const fetchedLedger = buildCanonicalUrlSet(input.fetchedPageUrls);
  const empty: FirecrawlAuthorEnrichmentResult = {
    usedFirecrawl: false,
    endpointsUsed: [],
    displayName: null,
    bio: null,
    avatarUrl: null,
    avatarSource: null,
    feedUrl: null,
    profileUrl: input.profileUrl || null,
    sameAs: [],
    articles: [],
    fetchedPageUrls: Array.from(fetchedLedger),
    nextArchiveUrls: [],
    jevVerifiedCount: 0,
    targetedBibliographySearchCompleted: false,
    targetedBibliographyQueriesCompleted: false,
    monitorPayload: null,
    errors: [],
  };

  if (!isFirecrawlConfigured(env) || isRetiredSubstackArchive("https://" + input.domain)) {
    return empty;
  }

  const initialExistingCount =
    input.existingArticlesCount ?? input.existingArticleUrls?.length ?? 0;
  if (
    !input.forceTrigger &&
    !shouldTriggerFirecrawlFallback({
      avatarUrl: input.existingAvatarUrl,
      articlesCount: initialExistingCount,
    })
  ) {
    return empty;
  }

  const maxArticles = input.maxArticles ?? MAX_ENRICHED_ARTICLES;
  const endpointsUsed = new Set<FirecrawlEndpointName>();
  const errors: string[] = [];
  const sameAs = new Set<string>();
  const articles: FirecrawlAuthorArticle[] = [];
  const unattributedProfileCandidates: FirecrawlAuthorArticle[] = [];
  const seenArticleUrls = buildCanonicalUrlSet(input.existingArticleUrls);
  const seenUrlIndex = new Map<string, number>();
  const nextArchiveMap = new Map<string, string>();
  const scrapedProfileDomains = new Set<string>();
  const trustedSameAsDomains = new Set<string>();
  const archiveHtmlByUrl: Record<string, { html: string; finalUrl: string }> = {};
  const targetedEditorialArchiveFailureUrls = new Set<string>();
  const attemptedEditorialArchiveKeys = new Set<string>();

  let displayName: string | null = null;
  let bio: string | null = input.bio?.trim() || null;
  let avatarUrl: string | null = input.existingAvatarUrl || null;
  let avatarSource: "firecrawl_scrape" | "firecrawl_search" | null = null;
  let feedUrl: string | null = null;
  let profileUrl: string | null = input.profileUrl || null;
  let jevVerifiedCount = 0;
  let attributionIncomplete = false;
  let targetedBibliographySearchCompleted = true;
  let targetedBibliographyQueriesCompleted = true;
  let archiveContinuationAttempted = false;

  const cleanDomain = input.domain.trim().toLowerCase().replace(/^www\./, "");
  const cleanAuthor = input.authorName.trim();
  const isX = cleanDomain === "x.com" || cleanDomain === "twitter.com";
  if (input.isPersonalSite && cleanDomain && !isX) {
    trustedSameAsDomains.add(cleanDomain);
  }

  const markFetched = (rawUrl: string | null | undefined) => {
    const canon = canonicalizeFirecrawlUrl(rawUrl);
    if (!canon) return;
    fetchedLedger.add(canon);
    nextArchiveMap.delete(canon);
  };

  const recordNextArchiveUrl = (rawUrl: string) => {
    const clean = sanitizeHttpUrl(rawUrl);
    if (!clean) return;
    const canon = canonicalizeFirecrawlUrl(clean);
    if (!canon || fetchedLedger.has(canon) || nextArchiveMap.has(canon)) return;
    nextArchiveMap.set(canon, clean);
  };

  const appendArticle = (art: FirecrawlAuthorArticle) => {
    if (isRetiredSubstackArchive(art.url) || !isArticleOwnedByAuthor(art, input)) return;
    const key = canonicalizeFirecrawlUrl(art.url) || art.url.toLowerCase().replace(/\/+$/, "");
    const existingIdx = seenUrlIndex.get(key);
    if (existingIdx !== undefined) {
      const existing = articles[existingIdx];
      if (!existing.cover_image_url && art.cover_image_url) {
        existing.cover_image_url = art.cover_image_url;
      }
      if (!existing.published_at && art.published_at) {
        existing.published_at = art.published_at;
      }
      if (!existing.summary && art.summary) {
        existing.summary = art.summary;
      }
      if (!existing.audio_url && art.audio_url) {
        existing.audio_url = art.audio_url;
      }
      if (existing.content_kind !== "podcast" && art.content_kind === "podcast") {
        existing.content_kind = "podcast";
      }
      return;
    }
    if (seenArticleUrls.has(key)) return;
    seenArticleUrls.add(key);
    const sourceDomain = art.source_domain || extractDomainFromUrl(art.url);
    const contentKind =
      art.content_kind ||
      classifyFirecrawlContentKind(art.url, art.title, art.summary, art.audio_url);
    seenUrlIndex.set(key, articles.length);
    articles.push({
      ...art,
      source_domain: sourceDomain,
      source_name: art.source_name || sourceDomain,
      content_kind: contentKind,
    });
  };

  const mergeScrapePage = (page: FirecrawlScrapeAuthorResult | null, requestedUrl?: string) => {
    if (!page) return;
    if (!page.ok) {
      if (page.error) errors.push(`scrape:${page.error}`);
      return;
    }
    if (requestedUrl) markFetched(requestedUrl);
    if (page.url) markFetched(page.url);
    const pageHost = extractDomainFromUrl(page.url);
    if (pageHost) scrapedProfileDomains.add(pageHost);
    if (!displayName && page.display_name) {
      displayName = sanitizeAuthorDisplayName(page.display_name, pageHost || cleanDomain) || page.display_name;
    }
    if (!bio && page.bio) {
      bio = sanitizeVerifiedAuthorBio(page.bio, [...articles, ...page.articles], {
        authorName: displayName || cleanAuthor,
        domain: pageHost || cleanDomain,
      });
    }
    if (!avatarUrl && page.avatar_url) {
      avatarUrl = page.avatar_url;
      avatarSource = "firecrawl_scrape";
    }
    if (!feedUrl && page.feed_url) feedUrl = page.feed_url;
    for (const u of page.same_as) {
      sameAs.add(u);
      const saHost = extractDomainFromUrl(u);
      if (saHost && !["x.com", "twitter.com", "github.com", "linkedin.com", "wikipedia.org"].includes(saHost)) {
        trustedSameAsDomains.add(saHost);
      }
    }
    let trustedAuthorScopedBibliography = false;
    try {
      const scrapePath = new URL(requestedUrl || page.url).pathname;
      trustedAuthorScopedBibliography =
        isBibliographyIndexPathname(scrapePath) &&
        hasCompleteAuthorNameEvidence(cleanAuthor, requestedUrl || page.url, page.display_name);
    } catch {
      trustedAuthorScopedBibliography = false;
    }
    const trustedPersonalScope = Boolean(
      input.isPersonalSite && pageHost && (pageHost === cleanDomain || pageHost.endsWith(`.${cleanDomain}`))
    );
    for (const art of page.articles) {
      if (
        trustedPersonalScope ||
        trustedAuthorScopedBibliography ||
        hasExplicitAuthorAttribution(art, cleanAuthor)
      ) {
        appendArticle(art);
      } else {
        // Multi-author profile pages often mix author cards with site-wide/recommended news.
        // The page URL containing the author's slug is not per-item proof of authorship;
        // keep these as candidates for attribution verification instead of trusting the page wholesale.
        unattributedProfileCandidates.push(art);
      }
    }
    for (const nextUrl of page.next_archive_urls || []) {
      recordNextArchiveUrl(nextUrl);
    }
  };

  const existingCount =
    input.existingArticlesCount ?? input.existingArticleUrls?.length ?? 0;

  // Step 1: If we already have a profile URL (or verified personal site homepage) NOT in fetchedPageUrls,
  // scrape it directly via `/v2/scrape` (`formats: ["markdown", "links"]`, 1 credit, 0 Jev calls!).
  const directTarget =
    profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  if (directTarget && !isUrlInCanonicalSet(directTarget, fetchedLedger)) {
    endpointsUsed.add("scrape");
    const scraped = await firecrawlScrapeAuthor(env, directTarget, {
      authorName: cleanAuthor,
      isPersonalSite: input.isPersonalSite,
      fetchedPageUrls: fetchedLedger,
      timeoutMs: PROFILE_SCRAPE_TIMEOUT_MS,
    });
    mergeScrapePage(scraped, directTarget);
  }

  // Step 2: Cross-Web Multi-Platform + Podcast Discovery via `/v2/search` (limit <= 10 = 2 credits max!)
  // NOTE: NO `[cleanDomain]` single-site lock for non-X authors!
  const needsMoreForTarget =
    input.forceCrossWebSearch === true ||
    !avatarUrl ||
    existingCount + countTextualFirecrawlWorks(articles) < TARGET_INITIAL_ARTICLES ||
    (!profileUrl && !input.isPersonalSite);

  if (!input.skipCrossWebSearch && needsMoreForTarget) {
    endpointsUsed.add("search");
    const searchOptions: FirecrawlSearchOptions = isX && input.handle
      ? {
          query: `site:x.com/${input.handle.replace(/^@+/, "")}`,
          domains: ["x.com", "twitter.com"],
          sources: [{ type: "web" }],
          limit: MAX_FIRECRAWL_SEARCH_LIMIT,
        }
      : {
          query: cleanAuthor ? `"${cleanAuthor}"` : cleanDomain,
          // Strategy A: cross-web + news (per-source limit auto-split to 5 + 5 = 10 = 2 credits!)
          sources: [{ type: "web" }, { type: "news" }],
          limit: MAX_FIRECRAWL_SEARCH_LIMIT,
        };

    const searchRes = await firecrawlSearch(env, searchOptions);
    if (!searchRes.ok && searchRes.error) {
      errors.push(`search:${searchRes.error}`);
    }

    const discoveredProfileUrls: string[] = [];
    const targetedBibliographyProfileKeys = new Set<string>();
    const targetedEditorialArchiveKeys = new Set<string>();
    const targetedEditorialArchiveSuccessKeys = new Set<string>();
    const rawSearchCandidates: FirecrawlAuthorArticle[] = [];

    const ingestSearchResults = (results: FirecrawlSearchResultItem[]) => {
      for (const r of results) {
        const normalizedProfile = !isX ? normalizeProfileCandidateUrl(r.url) : null;
        if (
          !isX &&
          normalizedProfile &&
          isProfilePageCandidate(normalizedProfile.profileUrl, cleanAuthor, r.title)
        ) {
          if (!feedUrl && normalizedProfile.discoveredFeedUrl) {
            feedUrl = normalizedProfile.discoveredFeedUrl;
          }
          const candidateProfileUrl = normalizedProfile.profileUrl;
          const canonP = canonicalizeFirecrawlUrl(candidateProfileUrl);
          if (
            canonP &&
            !discoveredProfileUrls.some((u) => canonicalizeFirecrawlUrl(u) === canonP)
          ) {
            // Prefer profiles on primary domain first
            const pHost = extractDomainFromUrl(candidateProfileUrl);
            if (pHost === cleanDomain) {
              discoveredProfileUrls.unshift(candidateProfileUrl);
            } else {
              discoveredProfileUrls.push(candidateProfileUrl);
            }
          }
          continue;
        }

        const itemDomain = extractDomainFromUrl(r.url) || cleanDomain;
        const audioUrl = AUDIO_EXT_RE.test(r.url) ? r.url : null;
        const contentKind = classifyFirecrawlContentKind(r.url, r.title, r.description, audioUrl);
        rawSearchCandidates.push({
          title: r.title,
          url: r.url,
          published_at: r.publishedAt,
          summary: r.description,
          source_name: itemDomain,
          source_domain: itemDomain,
          cover_image_url: r.imageUrl,
          author_name: r.author,
          content_kind: contentKind,
          audio_url: audioUrl,
        });
      }
    };

    ingestSearchResults(searchRes.results);

    // Primary-domain profile discovery: when cross-web Search didn't return a profile URL on
    // `cleanDomain`, try ONE lightweight `/v2/map` (1 credit) on `https://<cleanDomain>` so the
    // author's primary publication profile takes priority over third-party storefront/contributor pages.
    const hasPrimaryDomainProfile = discoveredProfileUrls.some(
      (u) => extractDomainFromUrl(u) === cleanDomain
    );
    if (
      !input.isPersonalSite &&
      !isX &&
      cleanDomain &&
      cleanAuthor &&
      !profileUrl &&
      !hasPrimaryDomainProfile
    ) {
      endpointsUsed.add("map");
      const primaryMapRes = await firecrawlMap(env, `https://${cleanDomain}`, {
        search: cleanAuthor,
        limit: 10,
      });
      if (!primaryMapRes.ok && primaryMapRes.error) {
        errors.push(`map:${primaryMapRes.error}`);
      } else if (primaryMapRes.links.length > 0) {
        for (const link of primaryMapRes.links) {
          if (extractDomainFromUrl(link) !== cleanDomain) continue;
          if (!isProfilePageCandidate(link, cleanAuthor)) continue;
          if (!profileUrlMatchesAuthorTokens(link, cleanAuthor)) continue;
          const canonLink = canonicalizeFirecrawlUrl(link);
          if (
            canonLink &&
            !discoveredProfileUrls.some((u) => canonicalizeFirecrawlUrl(u) === canonLink)
          ) {
            discoveredProfileUrls.unshift(link);
          }
        }
      }
    }

    // Prioritize primary-domain profiles first and journalism /profile/ or /author/ pages ahead
    // of storefront/book-publisher /contributor/ or academic /people/ pages.
    discoveredProfileUrls.sort(
      (a, b) =>
        scoreDiscoveredProfileUrl(b, cleanDomain, cleanAuthor) -
        scoreDiscoveredProfileUrl(a, cleanDomain, cleanAuthor)
    );

    // Optional secondary podcast/cross-platform search ONLY when explicitly requested OR
    // primary search yielded almost nothing (strictly within credit budget: limit=5 -> <= 2 credits)
    const shouldRunPodcastSearch =
      !isX &&
      Boolean(cleanAuthor) &&
      (input.includePodcastSearch === true ||
        (discoveredProfileUrls.length === 0 &&
          existingCount + articles.length < 3 &&
          rawSearchCandidates.length < 3));

    if (shouldRunPodcastSearch) {
      const podRes = await firecrawlSearch(env, {
        query: `"${cleanAuthor}" podcast OR interview`,
        sources: [{ type: "web" }],
        limit: 5,
      });
      if (podRes.ok) {
        ingestSearchResults(podRes.results);
      }
    }

    // Step 2a: Scrape discovered official author profile pages before uncertain keyword hits.
    // Do not stop at an arbitrary first/second profile while the textual bibliography is still
    // below target: mature author discovery follows the entity across a bounded set of distinct
    // authoritative profiles (primary publication, personal site, other publications/archives).
    // The 4-profile cap is a cost bound, not a completeness signal.
    let discoveredProfileScrapeCount = 0;
    const attemptedProfileScrapeKeys = new Set<string>();
    const failedProfileScrapeKeys = new Set<string>();
    const targetedProfileScore = (url: string): number => {
      const canon = canonicalizeFirecrawlUrl(url);
      return canon && targetedBibliographyProfileKeys.has(canon) ? 150 : 0;
    };
    const sortDiscoveredProfiles = () => {
      discoveredProfileUrls.sort(
        (a, b) =>
          scoreDiscoveredProfileUrl(b, cleanDomain, cleanAuthor) + targetedProfileScore(b) -
          (scoreDiscoveredProfileUrl(a, cleanDomain, cleanAuthor) + targetedProfileScore(a))
      );
    };
    const scrapeDiscoveredProfiles = async (scrapeLimit: number = MAX_DISCOVERED_PROFILE_SCRAPES) => {
      sortDiscoveredProfiles();
      for (const candidateProfileUrl of discoveredProfileUrls) {
        if (discoveredProfileScrapeCount >= scrapeLimit) break;
        if (
          discoveredProfileScrapeCount > 0 &&
          existingCount + countTextualFirecrawlWorks(articles) >= TARGET_INITIAL_ARTICLES
        ) {
          break;
        }
        const candidateHost = extractDomainFromUrl(candidateProfileUrl);
        if (!candidateHost) continue;
        let candidateIsBibliographyIndex = false;
        try {
          candidateIsBibliographyIndex = isBibliographyIndexPathname(new URL(candidateProfileUrl).pathname);
        } catch {
          candidateIsBibliographyIndex = false;
        }
        if (scrapedProfileDomains.has(candidateHost) && !candidateIsBibliographyIndex) continue;
        if (!profileUrl) profileUrl = candidateProfileUrl;
        sameAs.add(candidateProfileUrl);
        if (isUrlInCanonicalSet(candidateProfileUrl, fetchedLedger)) continue;
        const provisionalCanon = canonicalizeFirecrawlUrl(candidateProfileUrl);
        const isHighPrecisionEditorialArchive = Boolean(
          (provisionalCanon && targetedEditorialArchiveKeys.has(provisionalCanon)) ||
            isHighPrecisionEditorialArchiveUrl(candidateProfileUrl, cleanAuthor)
        );
        if (provisionalCanon && attemptedProfileScrapeKeys.has(provisionalCanon)) {
          if (
            failedProfileScrapeKeys.has(provisionalCanon) &&
            (targetedBibliographyProfileKeys.has(provisionalCanon) || isHighPrecisionEditorialArchive)
          ) {
            // A profile first discovered by broad search may fail before targeted facets establish
            // that it is bibliographic evidence. Do not retry it, but once rediscovered by a targeted
            // facet its known failure must still make deep discovery incomplete.
            targetedBibliographySearchCompleted = false;
            if (isHighPrecisionEditorialArchive) targetedEditorialArchiveFailureUrls.add(candidateProfileUrl);
          }
          continue;
        }
        if (provisionalCanon) attemptedProfileScrapeKeys.add(provisionalCanon);
        endpointsUsed.add("scrape");
        if (isHighPrecisionEditorialArchive && provisionalCanon) {
          attemptedEditorialArchiveKeys.add(provisionalCanon);
        }
        const profileScraped = await firecrawlScrapeAuthor(env, candidateProfileUrl, {
          authorName: cleanAuthor,
          isPersonalSite: NEWSLETTER_PLATFORM_SUFFIXES.some((s) => candidateHost.endsWith(s)),
          fetchedPageUrls: fetchedLedger,
          includeRawHtml: isHighPrecisionEditorialArchive,
          timeoutMs: PROFILE_SCRAPE_TIMEOUT_MS,
        });
        discoveredProfileScrapeCount += 1;
        const candidateCanon = canonicalizeFirecrawlUrl(candidateProfileUrl);
        if (isHighPrecisionEditorialArchive && profileScraped?.rawHtml) {
          archiveHtmlByUrl[candidateProfileUrl] = {
            html: profileScraped.rawHtml,
            finalUrl: profileScraped.url || candidateProfileUrl,
          };
        }
        if (
          candidateCanon &&
          (targetedBibliographyProfileKeys.has(candidateCanon) || isHighPrecisionEditorialArchive) &&
          (!profileScraped || profileScraped.ok !== true)
        ) {
          // A targeted author-archive hit is critical recall evidence. If its scrape fails,
          // sparse bibliographies remain incomplete rather than falsely terminal-exhausted.
          targetedBibliographySearchCompleted = false;
          if (isHighPrecisionEditorialArchive) targetedEditorialArchiveFailureUrls.add(candidateProfileUrl);
        }
        if (candidateCanon && (!profileScraped || profileScraped.ok !== true)) {
          failedProfileScrapeKeys.add(candidateCanon);
        }
        if (
          candidateCanon &&
          targetedEditorialArchiveKeys.has(candidateCanon) &&
          profileScraped?.ok === true
        ) {
          targetedEditorialArchiveSuccessKeys.add(candidateCanon);
        }
        mergeScrapePage(profileScraped, candidateProfileUrl);
      }
    };

    await scrapeDiscoveredProfiles();

    // Broad entity search is intentionally not enough for sparse bibliographies: its top results
    // are often podcasts, bookstore pages, and third-party reviews. When the textual target is
    // still unmet, run bounded targeted bibliographic query facets shaped the way humans search
    // for an author's works. These surface author archive pages and exact-byline essays that the
    // broad entity query misses, without hardcoding any publisher domains.
    const runTargetedBibliographicSearch = async (
      query: string,
      limit: number = MAX_FIRECRAWL_SEARCH_LIMIT
    ): Promise<{ ok: boolean; hitCount: number; archiveHitCount: number; directEditorialHitCount: number }> => {
      const bibliographicRes = await firecrawlSearch(env, {
        query,
        // Keep all slots in the long-tail web index instead of splitting with recency-biased
        // news results; older essays, author archive pages, and publication bibliographies are the
        // exact evidence needed for sparse author entities.
        sources: [{ type: "web" }],
        limit,
      });
      if (!bibliographicRes.ok) {
        targetedBibliographySearchCompleted = false;
        targetedBibliographyQueriesCompleted = false;
        if (bibliographicRes.error) {
          errors.push(`search:${bibliographicRes.error}`);
        }
      }
      let archiveHitCount = 0;
      let directEditorialHitCount = 0;
      for (const result of bibliographicRes.results) {
        const normalizedProfile = normalizeProfileCandidateUrl(result.url);
        if (!isProfilePageCandidate(normalizedProfile.profileUrl, cleanAuthor, result.title)) {
          const contentKind = classifyFirecrawlContentKind(result.url, result.title, result.description);
          const resultKey = canonicalizeFirecrawlUrl(result.url);
          if (
            resultKey &&
            !seenArticleUrls.has(resultKey) &&
            hasExplicitAuthorAttribution(
              {
                title: result.title,
                url: result.url,
                summary: result.description,
              },
              cleanAuthor
            ) &&
            isCleanAuthorWorkItem(
              {
                title: result.title,
                url: result.url,
                summary: result.description,
                content_kind: contentKind,
              },
              { authorName: cleanAuthor, isPersonalSite: input.isPersonalSite }
            )
          ) {
            directEditorialHitCount += 1;
          }
          continue;
        }
        const canonProfile = canonicalizeFirecrawlUrl(normalizedProfile.profileUrl);
        if (canonProfile) {
          targetedBibliographyProfileKeys.add(canonProfile);
          if (isHighPrecisionEditorialArchiveUrl(normalizedProfile.profileUrl, cleanAuthor)) {
            targetedEditorialArchiveKeys.add(canonProfile);
            archiveHitCount += 1;
          }
        }
      }
      ingestSearchResults(bibliographicRes.results);
      // Reserve a small additional bounded scrape budget for high-precision bibliographic
      // profiles; otherwise four broad-search directory/storefront profiles can consume the
      // entire budget before the NYT/Atlantic-style author archives are even discovered.
      await scrapeDiscoveredProfiles(
        MAX_DISCOVERED_PROFILE_SCRAPES + MAX_TARGETED_BIBLIOGRAPHY_EXTRA_PROFILE_SCRAPES
      );
      return {
        ok: bibliographicRes.ok,
        hitCount: bibliographicRes.results.length,
        archiveHitCount,
        directEditorialHitCount,
      };
    };

    const countExplicitlyAttributedTextualSearchHits = () => {
      const countedCandidateKeys = new Set<string>();
      return countTextualFirecrawlWorks(
        rawSearchCandidates.filter((candidate) => {
          if (!hasExplicitAuthorAttribution(candidate, cleanAuthor)) return false;
          const key = canonicalizeFirecrawlUrl(candidate.url);
          if (!key || seenArticleUrls.has(key) || countedCandidateKeys.has(key)) return false;
          countedCandidateKeys.add(key);
          return true;
        })
      );
    };
    const needsTargetedBibliography = () =>
      !isX &&
      Boolean(cleanAuthor) &&
      existingCount +
        countTextualFirecrawlWorks(articles) +
        countExplicitlyAttributedTextualSearchHits() <
        TARGET_INITIAL_ARTICLES;

    // Real Firecrawl `/v2/search` matrix evidence showed documented `inurl:` facets do not
    // reliably surface NYT/Atlantic-style archives and are dominated by bookstore metadata.
    // Human-shaped editorial genre facets perform better without hardcoding publisher domains.
    // Cost governance: the two strongest complementary facets are the default 4-credit targeted
    // pass. Extra facets are true fallbacks only when those searches transport-fail or surface
    // no high-precision archive/direct editorial hit at all; they are not a fixed 10-credit path.
    const targetedRuns: Array<Awaited<ReturnType<typeof runTargetedBibliographicSearch>>> = [];
    if (needsTargetedBibliography()) {
      targetedRuns.push(await runTargetedBibliographicSearch(`"${cleanAuthor}" op-ed`, MAX_FIRECRAWL_SEARCH_LIMIT));
    }
    if (needsTargetedBibliography() && targetedEditorialArchiveSuccessKeys.size < 2) {
      targetedRuns.push(await runTargetedBibliographicSearch(`"${cleanAuthor}" guest columnist`, MAX_FIRECRAWL_SEARCH_LIMIT));
    }
    const defaultFacetsUseful = targetedRuns.some(
      (run) => run.archiveHitCount > 0 || run.directEditorialHitCount > 0
    );
    const defaultFacetsTransportFailed = targetedRuns.length > 0 && targetedRuns.every((run) => run.ok !== true);
    const shouldRunFallbackFacets = defaultFacetsTransportFailed || !defaultFacetsUseful;
    if (needsTargetedBibliography() && targetedEditorialArchiveSuccessKeys.size < 2 && shouldRunFallbackFacets) {
      await runTargetedBibliographicSearch(`"${cleanAuthor}" guest essay`, MAX_FIRECRAWL_SEARCH_LIMIT);
    }
    if (needsTargetedBibliography() && targetedEditorialArchiveSuccessKeys.size < 2 && shouldRunFallbackFacets) {
      await runTargetedBibliographicSearch(`"${cleanAuthor}" longform`, MAX_FIRECRAWL_SEARCH_LIMIT);
    }
    if (needsTargetedBibliography() && targetedEditorialArchiveSuccessKeys.size < 2 && shouldRunFallbackFacets) {
      await runTargetedBibliographicSearch(`"${cleanAuthor}" newspaper`, MAX_FIRECRAWL_SEARCH_LIMIT);
    }

    for (const archiveKey of targetedEditorialArchiveKeys) {
      if (!attemptedEditorialArchiveKeys.has(archiveKey) && !fetchedLedger.has(archiveKey)) {
        targetedBibliographySearchCompleted = false;
        const rawArchiveUrl = discoveredProfileUrls.find((url) => canonicalizeFirecrawlUrl(url) === archiveKey);
        if (rawArchiveUrl) targetedEditorialArchiveFailureUrls.add(rawArchiveUrl);
      }
    }

    // Step 2b: Partition search candidates into trusted (0 Jev calls) vs uncertain cross-web (1 batched Jev call)
    const trustedDirectCandidates: FirecrawlAuthorArticle[] = [];
    const uncertainCrossWebCandidates: FirecrawlAuthorArticle[] = [];
    const seenCandidateUrls = new Set<string>();

    for (const candidate of rawSearchCandidates) {
      if (!isArticleOwnedByAuthor(candidate, input)) continue;
      const canon = canonicalizeFirecrawlUrl(candidate.url);
      if (!canon || seenArticleUrls.has(canon) || seenCandidateUrls.has(canon)) continue;
      seenCandidateUrls.add(canon);

      const candHost = extractDomainFromUrl(candidate.url) || "";

      // If we ALREADY scraped an authoritative profile page on this candidate's domain,
      // ignore unattributed keyword hits on that same domain (prevents briefing/mention leaks!)
      if (scrapedProfileDomains.has(candHost)) {
        const hasExplicitMatchingByline =
          Boolean(candidate.author_name) &&
          Boolean(cleanAuthor) &&
          namesRoughlyMatch(cleanAuthor, candidate.author_name || "");
        if (!hasExplicitMatchingByline) {
          continue;
        }
        trustedDirectCandidates.push(candidate);
        continue;
      }

      // Trusted personal site / same_as domain OR verified X handle post -> 0 Jev calls!
      if (
        trustedSameAsDomains.has(candHost) ||
        candHost === "x.com" ||
        candHost === "twitter.com"
      ) {
        trustedDirectCandidates.push(candidate);
        continue;
      }

      // Uncertain cross-web item from an unscraped domain -> send to 1 batched Jev check
      uncertainCrossWebCandidates.push(candidate);
    }

    for (const trusted of trustedDirectCandidates) {
      appendArticle(trusted);
    }

    if (
      uncertainCrossWebCandidates.length > 0 &&
      existingCount + articles.length < maxArticles
    ) {
      const verified = await verifyCrossWebCandidatesWithJev(
        env,
        uncertainCrossWebCandidates,
        {
          authorName: cleanAuthor,
          primaryDomain: cleanDomain,
          bio,
          knownTitles: articles.slice(0, 5).map((a) => a.title),
        },
        { fetchPageEvidence: true, preserveUnavailableEvidence: true, firecrawlEvidenceScrapeLimit: 3 }
      );
      jevVerifiedCount += verified.verifiedCount;
      if (verified.incomplete) attributionIncomplete = true;
      for (const art of verified.accepted) {
        appendArticle(art);
      }
    }
  }

  // Step 3: If we still have < TARGET_INITIAL_ARTICLES — or this is an explicit bottom-scroll
  // continuation — check unseen pagination links first, or call `/v2/map` if none found yet.
  const mapRoot = profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  if (
    mapRoot &&
    (input.forceCrossWebSearch === true ||
      existingCount + countTextualFirecrawlWorks(articles) < TARGET_INITIAL_ARTICLES)
  ) {
    archiveContinuationAttempted = true;
    if (nextArchiveMap.size === 0) {
      endpointsUsed.add("map");
      const mapRes = await firecrawlMap(env, mapRoot, {
        search: cleanAuthor || "articles",
        limit: 20,
      });
      if (!mapRes.ok && mapRes.error) {
        errors.push(`map:${mapRes.error}`);
      } else if (mapRes.links.length > 0) {
        for (const link of mapRes.links) {
          if (isUrlInCanonicalSet(link, fetchedLedger)) continue;
          if (
            ARCHIVE_PAGINATION_RE.test(link) ||
            isProfilePageCandidate(link, cleanAuthor)
          ) {
            recordNextArchiveUrl(link);
          }
        }
      }
    }

    // Fetch up to MAX_INITIAL_ARCHIVE_EXTRA_PAGES unseen archive pages to reach 20 articles,
    // leaving any remaining pagination URLs in `nextArchiveUrls` for on-demand bottom-scroll pagination!
    const unseenArchiveBatch = sortArchivePaginationUrls(
      Array.from(nextArchiveMap.values())
    ).slice(0, MAX_INITIAL_ARCHIVE_EXTRA_PAGES);

    if (unseenArchiveBatch.length > 0) {
      endpointsUsed.add("scrape");
      const extraPages = await Promise.all(
        unseenArchiveBatch.map((archiveUrl) =>
          firecrawlScrapeAuthor(env, archiveUrl, {
            authorName: cleanAuthor,
            isPersonalSite: input.isPersonalSite,
            fetchedPageUrls: fetchedLedger,
            timeoutMs: PROFILE_SCRAPE_TIMEOUT_MS,
          })
        )
      );
      for (let i = 0; i < unseenArchiveBatch.length; i += 1) {
        mergeScrapePage(extraPages[i], unseenArchiveBatch[i]);
      }
    }
  }

  if (unattributedProfileCandidates.length > 0) {
    const uniqueCandidates: FirecrawlAuthorArticle[] = [];
    const seenCandidateKeys = new Set<string>();
    for (const candidate of unattributedProfileCandidates) {
      const key = canonicalizeFirecrawlUrl(candidate.url) || candidate.url.toLowerCase().replace(/\/+$/, "");
      if (!key || seenArticleUrls.has(key) || seenCandidateKeys.has(key)) continue;
      seenCandidateKeys.add(key);
      uniqueCandidates.push(candidate);
    }
    if (uniqueCandidates.length > 0) {
      const verified = await verifyCrossWebCandidatesWithJev(
        env,
        uniqueCandidates,
        {
          authorName: cleanAuthor,
          primaryDomain: cleanDomain,
          bio,
          knownTitles: articles.slice(0, 5).map((a) => a.title),
        },
        { unattributedFallback: "reject", fetchPageEvidence: true, firecrawlEvidenceScrapeLimit: 1 }
      );
      jevVerifiedCount += verified.verifiedCount;
      if (verified.incomplete) attributionIncomplete = true;
      for (const art of verified.accepted) {
        appendArticle(art);
      }
    }
  }

  const monitorTarget = profileUrl || (input.isPersonalSite && !isX ? `https://${cleanDomain}/` : null);
  const monitorPayload = monitorTarget
    ? firecrawlMonitorPayload(monitorTarget, { authorName: cleanAuthor })
    : null;

  const finalArticlesSlice = articles.slice(0, maxArticles);
  const verifiedFinalBio = sanitizeVerifiedAuthorBio(bio, finalArticlesSlice, {
    authorName: displayName || cleanAuthor,
    domain: cleanDomain,
  });
  const initialTrimmedBio = input.bio?.trim() || null;

  return {
    usedFirecrawl: endpointsUsed.size > 0,
    endpointsUsed: Array.from(endpointsUsed),
    displayName,
    bio: verifiedFinalBio === initialTrimmedBio ? null : verifiedFinalBio,
    avatarUrl: avatarUrl === input.existingAvatarUrl ? null : avatarUrl,
    avatarSource,
    feedUrl,
    profileUrl,
    sameAs: Array.from(sameAs).slice(0, 20),
    articles: finalArticlesSlice,
    fetchedPageUrls: Array.from(fetchedLedger),
    nextArchiveUrls: sortArchivePaginationUrls(Array.from(nextArchiveMap.values())).slice(0, 25),
    jevVerifiedCount,
    attributionIncomplete,
    targetedBibliographySearchCompleted,
    targetedBibliographyQueriesCompleted,
    archiveContinuationAttempted,
    targetedEditorialArchiveFailures: Array.from(targetedEditorialArchiveFailureUrls).slice(0, 10),
    archiveHtmlByUrl: Object.keys(archiveHtmlByUrl).length > 0 ? archiveHtmlByUrl : undefined,
    monitorPayload,
    errors,
  };
}
