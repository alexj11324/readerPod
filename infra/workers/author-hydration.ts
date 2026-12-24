/**
 * Generic, bounded, D9-compliant SPA `<script>` Hydration JSON extractor
 * for Author portraits, biographies, and author-scoped social identity links.
 *
 * Strictly signal-driven (AGENTS.md D9, ADR-0012, ADR-0020):
 *   - ZERO hardcoded publisher domains, site-specific CSS selectors, or CDN heuristics.
 *   - Enforces strict script byte, cumulative char, JSON depth, node-visit, and nested-parse
 *     budgets to guarantee bounded O(1) wall-clock work and DoS resistance.
 *   - Binds portraits, bios, and social links strictly to the object or single-entity
 *     component wrapper matching the target author's normalized name or canonical profile path,
 *     pruning sibling staff members, article cards, and site-wide chrome.
 *   - Rejects publisher logos, favicons, SVGs, data URIs, tiny icons, wide banners,
 *     SSRF/private URLs, and cookie/navigation/archive boilerplate.
 */

import { validateSafePublicHttpUrl } from "./url-safety";

export const MAX_HYDRATION_SCRIPT_CHARS = 1_200_000;
export const MAX_TOTAL_HYDRATION_CHARS = 2_000_000;
export const MAX_HYDRATION_SCRIPTS_SCANNED = 24;
export const MAX_HYDRATION_JSON_DEPTH = 24;
export const MAX_HYDRATION_NODES_VISITED = 25_000;
const MAX_NESTED_JSON_PARSE_CALLS = 8;
const MAX_NESTED_JSON_STRING_CHARS = 250_000;
const MAX_SCOPED_DEPTH = 6;
const MAX_SCOPED_NODES = 600;

export interface AuthorHydrationSignals {
  avatarUrl: string | null;
  bio: string | null;
  sameAs: string[];
}

const AUTHOR_PROFILE_PATH_RE =
  /(?:^|\/)(?:author|authors|profile|profiles|writer|writers|contributor|contributors|columnist|columnists|staff|people|journalist|journalists|by|users)\/([^/?#]+)\/?$/i;

const HYDRATION_ASSIGNMENT_RE =
  /(?:(?:window|self|globalThis)\s*(?:\.\s*__[A-Za-z0-9_]{3,48}|\[\s*["']__[A-Za-z0-9_]{3,48}["']\s*\])|(?:var|let|const)\s+__(?:PRELOADED_STATE|INITIAL_STATE|INITIAL_DATA|APP_STATE|REDUX_STATE|APOLLO_STATE|NEXT_DATA|NUXT_DATA|PAGE_DATA|BOOTSTRAP)__)\s*=\s*/g;

const PERSON_NAME_KEYS = [
  "name",
  "displayName",
  "display_name",
  "fullName",
  "full_name",
  "authorName",
  "author_name",
  "bylineName",
  "byline_name",
  "contributorName",
  "contributor_name",
] as const;

const STRICT_PERSON_NAME_KEYS = new Set<string>([
  "displayname",
  "display_name",
  "fullname",
  "full_name",
  "authorname",
  "author_name",
  "bylinename",
  "byline_name",
  "contributorname",
  "contributor_name",
]);

const AUTHOR_URL_KEYS = [
  "url",
  "permalink",
  "profileUrl",
  "profile_url",
  "authorUrl",
  "author_url",
  "canonicalUrl",
  "canonical_url",
  "href",
  "path",
  "uri",
  "slug",
] as const;

const ARTICLE_CONTAINER_KEYS = new Set<string>([
  "posturl",
  "post_url",
  "posttitle",
  "post_title",
  "articleurl",
  "article_url",
  "articlebody",
  "article_body",
  "headline",
  "subhead",
  "subheadline",
  "standfirst",
  "dek",
  "kicker",
  "rubric",
  "datepublished",
  "date_published",
  "publishedat",
  "published_at",
  "pubdate",
  "storyurl",
  "story_url",
  "readtime",
  "readingtime",
  "reading_time",
  "wordcount",
  "word_count",
  "leadart",
  "lead_art",
  "leadimage",
  "lead_image",
  "heroimage",
  "hero_image",
  "featuredimage",
  "featured_image",
  "bodyhtml",
  "body_html",
  "bodytext",
  "body_text",
  "paragraphs",
  "commentcount",
  "comment_count",
  "paywalled",
  "ispaywalled",
  "is_paywalled",
  "bylines",
]);

const SKIP_SUBTREE_KEYS = new Set<string>([
  "article",
  "articles",
  "post",
  "posts",
  "story",
  "stories",
  "entry",
  "entries",
  "promo",
  "promos",
  "card",
  "cards",
  "newsletter",
  "newsletterlist",
  "newsletters",
  "featured",
  "latest",
  "recirculation",
  "mostpopular",
  "most_popular",
  "trending",
  "items",
  "feed",
  "river",
  "related",
  "recent",
  "team",
  "staff",
  "authors",
  "contributors",
  "recommendations",
  "sidebar",
  "navigation",
  "nav",
  "menu",
  "footer",
  "header_menu",
  "ads",
  "analytics",
  "tracking",
  "datalayer",
  "permissions",
  "paywall",
  "featureflags",
  "translations",
  "i18n",
]);

const DIRECT_AUTHOR_SUBCONTAINER_KEYS = new Set<string>([
  "header",
  "profile",
  "config",
  "props",
  "attributes",
  "identity",
  "author",
  "contributor",
  "person",
]);

function isNonAuthorSubtreeKey(rawKey: string): boolean {
  const low = rawKey.toLowerCase();
  if (SKIP_SUBTREE_KEYS.has(low)) return true;
  if (/(?:articles?|stor(?:y|ies)|posts?|entr(?:y|ies)|promos?|newsletters?)$/i.test(low)) return true;
  if (/cards?$/i.test(low) && !/^(?:author|profile|contributor|bio|writer|person)[_-]?cards?$/i.test(low)) {
    return true;
  }
  return false;
}

const PERSON_STRONG_CONTEXT_KEYS = new Set<string>([
  "authorurl",
  "author_url",
  "profileurl",
  "profile_url",
  "permalink",
  "bio",
  "longbio",
  "long_bio",
  "shortbio",
  "short_bio",
  "biography",
  "dangerousbio",
  "dangerous_bio",
  "authorbio",
  "author_bio",
  "profilebio",
  "profile_bio",
  "twitter",
  "x",
  "bluesky",
  "bsky",
  "mastodon",
  "github",
  "sameas",
  "same_as",
  "title",
  "jobtitle",
  "job_title",
  "role",
  "position",
  "avatar",
  "avatarurl",
  "avatar_url",
  "headshot",
  "headshoturl",
  "headshot_url",
  "image",
  "imageurl",
  "image_url",
  "photo",
  "photourl",
  "photo_url",
  "portrait",
  "portraiturl",
  "portrait_url",
  "profileimage",
  "profile_image",
  "profilephoto",
  "profile_photo",
  "authorimage",
  "author_image",
  "picture",
  "lede",
]);

const AUTHOR_URL_CONFLICT_KEYS = new Set<string>([
  "url",
  "permalink",
  "profileurl",
  "profile_url",
  "authorurl",
  "author_url",
  "canonicalurl",
  "canonical_url",
  "href",
  "path",
  "uri",
]);

const GENERIC_NON_AUTHOR_CONTAINER_KEYS = new Set<string>([
  "pageprops",
  "initialstate",
  "preloadedstate",
  "props",
  "state",
  "store",
  "article",
  "story",
  "post",
  "entry",
  "page",
  "document",
  "content",
  "newsletter",
  "card",
  "promo",
  "hero",
  "feature",
  "feed",
  "river",
  "list",
  "items",
  "results",
  "response",
  "responses",
  "query",
  "queries",
]);

const PAGE_OR_COLLECTION_WRAPPER_KEYS = new Set<string>([
  "pageprops",
  "buildid",
  "router",
  "articles",
  "posts",
  "stories",
  "items",
  "river",
  "feed",
  "related",
  "recommendations",
  "sections",
  "blocks",
  "authors",
  "contributors",
  "staff",
  "team",
]);

const EXPLICIT_AUTHOR_CONTAINER_KEYS = new Set<string>([
  "author",
  "contributor",
  "writer",
  "profile",
  "person",
  "byline",
  "columnist",
  "journalist",
  "reporter",
  "staffmember",
  "staff_member",
  "authorinfo",
  "author_info",
  "authorprofile",
  "author_profile",
  "authordata",
  "author_data",
  "contributorinfo",
  "contributor_info",
  "contributorprofile",
  "contributor_profile",
  "authorheader",
  "author_header",
]);

const AUTHOR_ONLY_ENTITY_FIELDS = new Set<string>([
  "bio",
  "longbio",
  "long_bio",
  "shortbio",
  "short_bio",
  "biography",
  "dangerousbio",
  "dangerous_bio",
  "authorbio",
  "author_bio",
  "profilebio",
  "profile_bio",
  "avatar",
  "avatarurl",
  "avatar_url",
  "headshot",
  "headshoturl",
  "headshot_url",
  "profileimage",
  "profile_image",
  "profilephoto",
  "profile_photo",
  "authorimage",
  "author_image",
]);

const GENERIC_SINGLE_WORD_LABELS = new Set<string>([
  "default",
  "square",
  "portrait",
  "original",
  "small",
  "medium",
  "large",
  "thumbnail",
  "image",
  "photo",
  "avatar",
  "headshot",
  "header",
  "footer",
  "nav",
  "main",
  "root",
  "page",
  "body",
  "content",
  "primary",
  "secondary",
  "hero",
  "banner",
  "icon",
  "logo",
  "card",
  "item",
]);

const BYLINE_ONLY_NAME_KEYS = new Set<string>([
  "authorname",
  "author_name",
  "bylinename",
  "byline_name",
  "contributorname",
  "contributor_name",
]);

const NON_PORTRAIT_IMAGE_KEYS = new Set<string>([
  "banner",
  "bannerimage",
  "banner_image",
  "bannerurl",
  "banner_url",
  "cover",
  "coverimage",
  "cover_image",
  "coverurl",
  "cover_url",
  "hero",
  "heroimage",
  "hero_image",
  "logo",
  "sitelogo",
  "site_logo",
  "publisherlogo",
  "publisher_logo",
  "brandlogo",
  "brand_logo",
  "favicon",
  "icon",
  "siteicon",
  "site_icon",
  "lqip",
  "lqipsrc",
  "lqip_src",
  "placeholder",
  "backgroundimage",
  "background_image",
  "bgimage",
  "bg_image",
  "ogimage",
  "og_image",
  "socialimage",
  "social_image",
  "shareimage",
  "share_image",
  "promoimage",
  "promo_image",
  "fallbackimage",
  "defaultimage",
]);

const DEDICATED_PORTRAIT_KEY_RE =
  /(?:avatar|portrait|headshot|profile[-_]?(?:image|photo|pic)|author[-_]?(?:image|photo|pic)|photo|lede|square)/i;

const IMAGE_URL_FIELD_KEYS = new Set<string>([
  "src",
  "url",
  "contenturl",
  "content_url",
  "secureurl",
  "secure_url",
  "avatar",
  "avatarurl",
  "avatar_url",
  "portrait",
  "portraiturl",
  "portrait_url",
  "headshot",
  "headshoturl",
  "headshot_url",
  "profileimage",
  "profile_image",
  "profilephoto",
  "profile_photo",
  "authorimage",
  "author_image",
  "image",
  "imageurl",
  "image_url",
  "photo",
  "photourl",
  "photo_url",
  "picture",
  "pictureurl",
  "picture_url",
  "srcset",
]);

const IMAGE_CONTAINER_KEYS = new Set<string>([
  "image",
  "img",
  "avatar",
  "portrait",
  "headshot",
  "profileimage",
  "profile_image",
  "profilephoto",
  "profile_photo",
  "authorimage",
  "author_image",
  "photo",
  "picture",
  "lede",
  "media",
  "thumbnail",
  "thumbnails",
  "sources",
  "square",
  "crops",
  "renditions",
  "config",
  "props",
  "sm",
  "md",
  "lg",
  "xl",
  "default",
  "original",
  "large",
  "medium",
  "small",
]);

const BIO_PRIMARY_KEYS = new Set<string>([
  "longbio",
  "long_bio",
  "bio",
  "biography",
  "dangerousbio",
  "dangerous_bio",
  "description",
  "about",
  "authorbio",
  "author_bio",
  "profilebio",
  "profile_bio",
]);

const BIO_SECONDARY_KEYS = new Set<string>([
  "shortbio",
  "short_bio",
  "dangerousshortbio",
  "dangerous_short_bio",
  "summary",
  "excerpt",
  "blurb",
  "content",
  "plaintext",
  "html",
  "body",
]);

const BIO_ROLE_KEYS = new Set<string>([
  "title",
  "jobtitle",
  "job_title",
  "role",
  "position",
  "bylinetitle",
  "byline_title",
]);

const TRACKING_OR_DECORATIVE_IMG_RE =
  /(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|gravatar\.com\/avatar\/000|\/stat\?|\/track\?|\/blank\.(?:gif|png))/i;

const FAVICON_OR_TINY_ICON_URL_RE =
  /(?:\/(?:favicons?|icons?|sprites?)\/|(?:^|\/)(?:favicon|apple-touch-icon|site-icon|mstile|mask-icon|android-chrome|safari-pinned)(?:[-_.\d@a-z]*)\.[a-z0-9]{2,5}(?:[?#].*)?$|-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:[?#].*)?$|\.(?:ico|svg)(?:[?#].*)?$)/i;

const GENERIC_LOGO_OR_FALLBACK_RE =
  /(?:\/(?:logos?|brand-assets?)\/|(?:^|[/_.-])(?:logo|wordmark|masthead|brand-mark|default[-_.]?og|og[-_.]?default|social[-_.]?default|share[-_.]?default|default[-_.]?avatar|placeholder)(?:[/_.-]|$))/i;

const NON_PORTRAIT_ALT_RE =
  /\b(?:logo|wordmark|favicon|icon|banner|advertisement|sponsor|newsletter)\b/i;

const BOILERPLATE_BIO_RE =
  /(?:\b(?:we\s+use\s+cookies|accept\s+(?:all\s+)?cookies|cookie\s+(?:policy|settings|preferences)|privacy\s+policy|terms\s+of\s+(?:service|use)|all\s+rights\s+reserved|skip\s+to\s+(?:main\s+)?content|javascript\s+is\s+required|sign\s+up\s+for\s+(?:our\s+)?newsletter|subscribe\s+(?:now|today|to\s+our)|already\s+a\s+subscriber|do\s+not\s+sell\s+my\s+(?:personal\s+)?info)\b|^(?:all\s+)?(?:articles|stories|posts|essays|columns|latest(?:\s+\w+)?|archive|author\s+archive|read\s+(?:the\s+)?latest)\s+(?:written\s+)?(?:by|for|from)\b)/i;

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

const RESERVED_GITHUB_PATHS = new Set<string>([
  "about",
  "account",
  "apps",
  "collections",
  "contact",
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

const EXCLUDED_MASTODON_HOSTS = new Set<string>([
  "medium.com",
  "youtube.com",
  "www.youtube.com",
  "tiktok.com",
  "www.tiktok.com",
  "threads.net",
  "www.threads.net",
  "threads.com",
  "www.threads.com",
  "instagram.com",
  "www.instagram.com",
  "x.com",
  "twitter.com",
  "github.com",
  "linkedin.com",
  "www.linkedin.com",
  "bsky.app",
  "facebook.com",
  "www.facebook.com",
  "reddit.com",
  "www.reddit.com",
  "substack.com",
]);

const COMPONENT_TAG_NAMES = new Set<string>([
  "image",
  "img",
  "html",
  "text",
  "body",
  "div",
  "section",
  "header",
  "footer",
  "sidebar",
  "column",
  "row",
  "grid",
  "card",
  "link",
  "button",
  "nav",
  "list",
  "feed",
  "wrapper",
  "container",
  "module",
  "block",
  "page",
  "layout",
  "root",
  "main",
  "aside",
  "article",
  "span",
  "figure",
  "picture",
]);

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function decodeBasicHtmlEntities(input: string): string {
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
    .replace(/&#(\d+);/g, (_m, dec: string) => {
      const code = Number.parseInt(dec, 10);
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : "";
    })
    .replace(/&#x([0-9a-f]+);/gi, (_m, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : "";
    })
    .replace(/&amp;/gi, "&");
}

function stripTags(raw: string): string {
  return decodeBasicHtmlEntities(raw.replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}

function foldPersonName(raw: string | null | undefined): string {
  if (!raw) return "";
  return stripTags(raw)
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/^@+/, "")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function nameToSlug(foldedName: string): string {
  return foldedName ? foldedName.replace(/\s+/g, "-").slice(0, 120) : "";
}

const STATIC_ASSET_PATH_EXT_RE =
  /\.(?:jpg|jpeg|png|webp|avif|gif|svg|ico|css|js|mjs|json|xml|pdf|mp3|mp4|woff2?)$/i;

function extractCanonicalAuthorPath(rawUrl: string, baseUrl?: string): { path: string; slug: string } | null {
  try {
    const parsed = baseUrl ? new URL(rawUrl, baseUrl) : new URL(rawUrl);
    const cleanPath = parsed.pathname.replace(/\/+$/, "").toLowerCase();
    if (STATIC_ASSET_PATH_EXT_RE.test(cleanPath)) return null;
    const m = AUTHOR_PROFILE_PATH_RE.exec(cleanPath);
    if (!m) return null;
    let slug = m[1];
    try {
      slug = decodeURIComponent(slug);
    } catch {
      // keep raw slug
    }
    const normSlug = foldPersonName(slug).replace(/\s+/g, "-");
    if (!normSlug || normSlug.length < 2) return null;
    return { path: cleanPath, slug: normSlug };
  } catch {
    return null;
  }
}

function resolveSafePublicImageUrl(raw: string, baseUrl: string): string | null {
  const cleaned = decodeBasicHtmlEntities(raw).trim();
  if (!cleaned || /^(?:data|javascript|vbscript|blob):/i.test(cleaned)) return null;
  const validated = validateSafePublicHttpUrl(cleaned, baseUrl);
  if (!validated.ok) return null;
  return validated.url.toString();
}

function isLikelyLogoOrIconUrl(url: string): boolean {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return true;
  }
  const full = parsed.toString();
  const pathname = parsed.pathname;
  if (TRACKING_OR_DECORATIVE_IMG_RE.test(full)) return true;
  if (FAVICON_OR_TINY_ICON_URL_RE.test(full)) return true;
  if (GENERIC_LOGO_OR_FALLBACK_RE.test(pathname)) return true;
  return false;
}

function isLikelyComponentTag(value: string, obj: Record<string, unknown>): boolean {
  const trimmed = value.trim();
  if (!trimmed) return false;
  const looksLikeWrapper =
    isPlainObject(obj.config) ||
    isPlainObject(obj.props) ||
    Array.isArray(obj.children) ||
    isPlainObject(obj.componentGroups);
  if (!looksLikeWrapper) return false;
  const lower = trimmed.toLowerCase();
  if (COMPONENT_TAG_NAMES.has(lower)) return true;
  return /^[a-z][a-z0-9]*(?:-[a-z0-9]+)+$/.test(trimmed);
}

const RASTER_IMAGE_PATH_EXT_RE = /\.(?:jpg|jpeg|png|webp|avif|gif)$/i;
const DATED_MEDIA_PATH_PREFIX_RE =
  /(?:^|\/)(?:wp-content\/uploads|uploads|images?|photos?|media|assets)\/(?:19|20)\d{2}\/\d{2}\//i;

function isDatedOrHtmlArticleUrl(raw: string, baseUrl: string): boolean {
  try {
    const parsed = baseUrl ? new URL(raw, baseUrl) : new URL(raw);
    const pathname = parsed.pathname;
    if (extractCanonicalAuthorPath(raw, baseUrl)) return false;
    if (/\.html?$/i.test(pathname)) return true;
    if (
      /\/(?:19|20)\d{2}\/\d{2}\//.test(pathname) &&
      !RASTER_IMAGE_PATH_EXT_RE.test(pathname) &&
      !DATED_MEDIA_PATH_PREFIX_RE.test(pathname)
    ) {
      return true;
    }
    return false;
  } catch {
    return false;
  }
}

function isArticleOrPostContainer(obj: Record<string, unknown>, baseUrl = ""): boolean {
  for (const key of Object.keys(obj)) {
    const low = key.toLowerCase();
    if (ARTICLE_CONTAINER_KEYS.has(low)) {
      const val = obj[key];
      if (val !== null && val !== undefined && val !== "" && val !== false) {
        return true;
      }
    }
  }
  if (
    typeof obj.hed === "string" &&
    obj.hed.trim() &&
    typeof obj.dek === "string" &&
    obj.dek.trim()
  ) {
    return true;
  }
  for (const urlKey of ["url", "canonicalUrl", "canonical_url", "permalink", "path"]) {
    const rawUrl = obj[urlKey];
    if (typeof rawUrl === "string" && rawUrl.trim() && isDatedOrHtmlArticleUrl(rawUrl, baseUrl)) {
      return true;
    }
  }
  for (const typeKey of ["__typename", "type", "contentType", "content_type", "kind"]) {
    const rawType = obj[typeKey];
    if (typeof rawType === "string" && rawType.trim()) {
      const isAuthorType = /(?:author|person|contributor|profile|writer|staff|journalist|reporter|columnist|bio)/i.test(rawType);
      const isArticleType = /(?:article|story|post|newsletter|episode|video|podcast|issue|promo|advert|banner|feeditem|card)/i.test(rawType);
      if (isArticleType && !isAuthorType) return true;
    }
  }
  if (typeof obj.name === "string" && isLikelyComponentTag(obj.name, obj)) {
    const tag = obj.name.toLowerCase();
    const isAuthorTag = /(?:author|profile|contributor|bio|writer)/i.test(tag);
    const isNonAuthorTag = /(?:story|article|post|card|newsletter|promo|banner|nav|footer|site-header)/i.test(tag);
    if (isNonAuthorTag && !isAuthorTag) return true;
  }
  return false;
}

function hasStrongAuthorTypeOrKey(
  obj: Record<string, unknown>,
  containerKey: string | null
): boolean {
  if (containerKey && EXPLICIT_AUTHOR_CONTAINER_KEYS.has(containerKey.toLowerCase())) {
    return true;
  }
  for (const typeKey of ["__typename", "type", "contentType", "content_type", "kind"]) {
    const rawType = obj[typeKey];
    if (
      typeof rawType === "string" &&
      /(?:author|person|contributor|profile|writer|staff|journalist|reporter|columnist|bio)/i.test(rawType)
    ) {
      return true;
    }
  }
  if (
    typeof obj.name === "string" &&
    isLikelyComponentTag(obj.name, obj) &&
    /(?:author|profile|contributor|bio|writer|byline|staff|person)/i.test(obj.name)
  ) {
    return true;
  }
  return false;
}

function hasExplicitAuthorMarker(
  obj: Record<string, unknown>,
  containerKey: string | null
): boolean {
  if (hasStrongAuthorTypeOrKey(obj, containerKey)) return true;
  for (const key of Object.keys(obj)) {
    if (AUTHOR_ONLY_ENTITY_FIELDS.has(key.toLowerCase())) {
      const val = obj[key];
      if (val !== null && val !== undefined && val !== "" && val !== false) {
        return true;
      }
    }
  }
  return false;
}

function isGenericPageOrArticleContainer(
  obj: Record<string, unknown>,
  containerKey: string | null,
  baseUrl: string
): boolean {
  if (isArticleOrPostContainer(obj, baseUrl)) return true;
  if (containerKey && GENERIC_NON_AUTHOR_CONTAINER_KEYS.has(containerKey.toLowerCase())) {
    return true;
  }
  for (const key of Object.keys(obj)) {
    const low = key.toLowerCase();
    if (PAGE_OR_COLLECTION_WRAPPER_KEYS.has(low)) {
      const val = obj[key];
      if (val !== null && val !== undefined && val !== "" && val !== false) {
        return true;
      }
    }
  }
  // An object with an article-style `title` and no explicit author markers is a page/article container, not an author scope.
  if (typeof obj.title === "string" && obj.title.trim() && !hasExplicitAuthorMarker(obj, containerKey)) {
    return true;
  }
  return false;
}

function isMediaAssetObject(obj: Record<string, unknown>, baseUrl: string): boolean {
  for (const typeKey of ["__typename", "type", "contentType", "content_type", "kind"]) {
    const rawType = obj[typeKey];
    if (
      typeof rawType === "string" &&
      /^(?:image|imageobject|photo|media|mediaobject|asset|picture|file|crop|rendition|thumbnail)$/i.test(rawType.trim())
    ) {
      return true;
    }
  }
  const keysLower = Object.keys(obj).map((k) => k.toLowerCase());
  const hasStrongPersonField = keysLower.some((k) => PERSON_STRONG_CONTEXT_KEYS.has(k));
  if (hasStrongPersonField) return false;
  const hasAssetHint = keysLower.some((k) =>
    k === "src" || k === "srcset" || k === "width" || k === "height" || k === "aspectratio" || k === "aspect_ratio" || k === "mimetype"
  );
  if (hasAssetHint) return true;
  for (const urlKey of ["url", "href", "path", "uri", "canonicalUrl", "canonical_url"]) {
    const val = obj[urlKey];
    if (typeof val === "string" && val.trim()) {
      if (extractCanonicalAuthorPath(val, baseUrl)) return false;
      try {
        const parsed = baseUrl ? new URL(val, baseUrl) : new URL(val);
        if (STATIC_ASSET_PATH_EXT_RE.test(parsed.pathname)) return true;
      } catch {
        // ignore
      }
    }
  }
  return false;
}

function extractNodePersonIdentity(
  obj: Record<string, unknown>,
  baseUrl: string
): { names: string[]; authorPaths: Array<{ path: string; slug: string }>; matchedOnlyBylineKey: boolean } {
  const names: string[] = [];
  const authorPaths: Array<{ path: string; slug: string }> = [];
  let matchedNonBylineName = false;
  let matchedBylineName = false;

  for (const key of PERSON_NAME_KEYS) {
    const val = obj[key];
    if (typeof val !== "string" || !val.trim()) continue;
    if (key === "name" && isLikelyComponentTag(val, obj)) continue;
    const folded = foldPersonName(val);
    if (folded && folded.length <= 80) {
      names.push(folded);
      if (BYLINE_ONLY_NAME_KEYS.has(key.toLowerCase())) {
        matchedBylineName = true;
      } else {
        matchedNonBylineName = true;
      }
    }
  }

  for (const key of AUTHOR_URL_KEYS) {
    if (key === "slug") continue;
    const val = obj[key];
    if (typeof val !== "string" || !val.trim()) continue;
    const parsedPath = extractCanonicalAuthorPath(val, baseUrl);
    if (parsedPath) authorPaths.push(parsedPath);
  }

  return {
    names,
    authorPaths,
    matchedOnlyBylineKey: matchedBylineName && !matchedNonBylineName && authorPaths.length === 0,
  };
}

function nodeConflictsWithTarget(
  obj: Record<string, unknown>,
  targetName: string,
  targetSlug: string,
  baseUrl: string,
  pageAuthorPath: { path: string; slug: string } | null = null
): boolean {
  let nodeMatchesTargetName = false;

  // Check strict person-name keys first (authorName, displayName, fullName, etc.)
  for (const key of Object.keys(obj)) {
    const low = key.toLowerCase();
    if (!STRICT_PERSON_NAME_KEYS.has(low)) continue;
    const val = obj[key];
    if (typeof val !== "string" || !val.trim()) continue;
    const folded = foldPersonName(val);
    if (folded && targetName) {
      if (folded !== targetName) return true;
      nodeMatchesTargetName = true;
    }
  }
  // Check `name` when it clearly looks like a different human name (including CJK/non-Latin names)
  if (typeof obj.name === "string" && obj.name.trim() && !isLikelyComponentTag(obj.name, obj)) {
    const folded = foldPersonName(obj.name);
    if (folded && targetName) {
      if (folded === targetName) {
        nodeMatchesTargetName = true;
      } else if (!isMediaAssetObject(obj, baseUrl)) {
        const keysLower = Object.keys(obj).map((k) => k.toLowerCase());
        const hasStrongPersonContext = keysLower.some((k) => PERSON_STRONG_CONTEXT_KEYS.has(k));
        const hasUrlContext = keysLower.some((k) => AUTHOR_URL_CONFLICT_KEYS.has(k));
        const hasAuthorType = hasStrongAuthorTypeOrKey(obj, null);
        const hasPersonContext = hasStrongPersonContext || hasUrlContext || hasAuthorType;
        if (hasPersonContext) {
          const words = folded.split(" ").filter(Boolean);
          const hasNonLatin = /[^\u0000-\u007F]/.test(folded);
          const isCjkOrNonLatinName = hasNonLatin && folded.length >= 2 && folded.length <= 40 && words.length <= 4;
          const isMultiWordLatinName = words.length >= 2 && words.length <= 4;
          const isSingleWordPersonEntity =
            words.length === 1 &&
            folded.length >= 2 &&
            !GENERIC_SINGLE_WORD_LABELS.has(folded) &&
            (hasAuthorType || keysLower.some((k) => AUTHOR_ONLY_ENTITY_FIELDS.has(k)));
          if (isCjkOrNonLatinName || isMultiWordLatinName || isSingleWordPersonEntity) {
            return true;
          }
        }
      }
    }
  }
  // Check ALL author profile URL keys (except bare `slug`) pointing to a different author slug
  for (const key of Object.keys(obj)) {
    if (!AUTHOR_URL_CONFLICT_KEYS.has(key.toLowerCase())) continue;
    const val = obj[key];
    if (typeof val !== "string" || !val.trim()) continue;
    const parsed = extractCanonicalAuthorPath(val, baseUrl);
    if (parsed && targetSlug && parsed.slug !== targetSlug) {
      // Allow canonical page path when the node's own name matches target (e.g. romanized CJK or shortened slug)
      if (pageAuthorPath && parsed.path === pageAuthorPath.path && (nodeMatchesTargetName || !targetName)) {
        continue;
      }
      return true;
    }
  }
  return false;
}

/**
 * Linear O(N) balanced JSON extractor starting at `{` or `[`.
 * Respects string literals, escapes, char cap, and max nesting depth without regex backtracking.
 */
function sliceBalancedJsonLiteral(
  source: string,
  startIdx: number,
  maxChars: number,
  maxDepth: number
): string | null {
  const open = source[startIdx];
  if (open !== "{" && open !== "[") return null;

  const endLimit = Math.min(source.length, startIdx + maxChars);
  let depth = 0;
  let inString = false;
  let escaped = false;

  for (let i = startIdx; i < endLimit; i += 1) {
    const ch = source[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === "\\") {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '"') {
      inString = true;
      continue;
    }
    if (ch === "{" || ch === "[") {
      depth += 1;
      if (depth > maxDepth + 8) {
        // Hard DoS guard: refuse absurdly nested JSON payloads before JSON.parse
        return null;
      }
    } else if (ch === "}" || ch === "]") {
      depth -= 1;
      if (depth === 0) {
        return source.slice(startIdx, i + 1);
      }
      if (depth < 0) return null;
    }
  }
  return null;
}

/**
 * Single-pass ECMAScript string-literal escape decoder (without eval).
 * Decodes `\\`, `\'`, `\"`, `\n`, `\r`, `\t`, `\b`, `\f`, `\v`, `\0`, `\xHH`, `\uHHHH`, `\u{H...}`
 * in one linear scan so valid escaped sequences like `\\n` are never corrupted into raw newlines.
 */
function decodeJsStringLiteralBody(inner: string): string {
  let out = "";
  for (let idx = 0; idx < inner.length; idx += 1) {
    const ch = inner[idx];
    if (ch !== "\\" || idx + 1 >= inner.length) {
      out += ch;
      continue;
    }
    idx += 1;
    const esc = inner[idx];
    switch (esc) {
      case "\\":
        out += "\\";
        break;
      case "'":
        out += "'";
        break;
      case '"':
        out += '"';
        break;
      case "n":
        out += "\n";
        break;
      case "r":
        out += "\r";
        break;
      case "t":
        out += "\t";
        break;
      case "b":
        out += "\b";
        break;
      case "f":
        out += "\f";
        break;
      case "v":
        out += "\v";
        break;
      case "0":
        out += "\0";
        break;
      case "x": {
        const hex = inner.slice(idx + 1, idx + 3);
        if (/^[0-9a-fA-F]{2}$/.test(hex)) {
          out += String.fromCharCode(Number.parseInt(hex, 16));
          idx += 2;
        } else {
          out += "x";
        }
        break;
      }
      case "u": {
        if (inner[idx + 1] === "{") {
          const closeBrace = inner.indexOf("}", idx + 2);
          if (closeBrace !== -1 && closeBrace - (idx + 2) <= 6) {
            const hex = inner.slice(idx + 2, closeBrace);
            if (/^[0-9a-fA-F]+$/.test(hex)) {
              const cp = Number.parseInt(hex, 16);
              if (cp <= 0x10ffff) {
                out += String.fromCodePoint(cp);
                idx = closeBrace;
                break;
              }
            }
          }
        }
        const hex4 = inner.slice(idx + 1, idx + 5);
        if (/^[0-9a-fA-F]{4}$/.test(hex4)) {
          out += String.fromCharCode(Number.parseInt(hex4, 16));
          idx += 4;
        } else {
          out += "u";
        }
        break;
      }
      case "\n":
        break;
      case "\r":
        if (inner[idx + 1] === "\n") idx += 1;
        break;
      default:
        out += esc;
        break;
    }
  }
  return out;
}

/**
 * Extracts a quoted JS string argument from `JSON.parse("...")` or `JSON.parse('...')`.
 */
function extractJsonParseStringArg(
  source: string,
  startIdx: number,
  maxChars: number
): string | null {
  const quote = source[startIdx];
  if (quote !== '"' && quote !== "'") return null;
  const endLimit = Math.min(source.length, startIdx + maxChars);
  let escaped = false;
  for (let i = startIdx + 1; i < endLimit; i += 1) {
    const ch = source[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (ch === "\\") {
      escaped = true;
      continue;
    }
    if (ch === quote) {
      const rawLiteral = source.slice(startIdx, i + 1);
      if (quote === '"') {
        try {
          const decoded = JSON.parse(rawLiteral);
          if (typeof decoded === "string") return decoded;
        } catch {
          // Fall back to single-pass JS string decoder (e.g. `\'` inside double-quoted JS string)
        }
      }
      return decodeJsStringLiteralBody(source.slice(startIdx + 1, i));
    }
  }
  return null;
}

function parseJsonWithDepthCap(rawJson: string): unknown | null {
  if (!rawJson || rawJson.length > MAX_HYDRATION_SCRIPT_CHARS) return null;
  // Quick linear pre-check so deeply nested adversarial payloads fail before recursive parsing
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = 0; i < rawJson.length; i += 1) {
    const ch = rawJson[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === '"') inString = false;
      continue;
    }
    if (ch === '"') {
      inString = true;
    } else if (ch === "{" || ch === "[") {
      depth += 1;
      if (depth > MAX_HYDRATION_JSON_DEPTH + 12) return null;
    } else if (ch === "}" || ch === "]") {
      depth -= 1;
      if (depth < 0) return null;
    }
  }
  if (depth !== 0) return null;
  try {
    return JSON.parse(rawJson) as unknown;
  } catch {
    return null;
  }
}

/**
 * Extracts bounded inline hydration JSON documents from `<script>` tags without ReDoS.
 */
function extractHydrationJsonPayloads(html: string): unknown[] {
  const payloads: unknown[] = [];
  const lowerHtml = html.toLowerCase();
  let cursor = 0;
  let totalCharsScanned = 0;

  while (
    cursor < html.length &&
    payloads.length < MAX_HYDRATION_SCRIPTS_SCANNED &&
    totalCharsScanned < MAX_TOTAL_HYDRATION_CHARS
  ) {
    const openStart = lowerHtml.indexOf("<script", cursor);
    if (openStart === -1) break;
    const openEnd = html.indexOf(">", openStart + 7);
    if (openEnd === -1) break;
    const closeStart = lowerHtml.indexOf("</script", openEnd + 1);
    if (closeStart === -1) break;
    const closeEnd = html.indexOf(">", closeStart + 8);
    cursor = closeEnd === -1 ? closeStart + 9 : closeEnd + 1;

    const attrText = html.slice(openStart + 7, openEnd);
    // External scripts have no inline hydration payload
    if (/\bsrc\s*=/i.test(attrText)) continue;
    // Skip JSON-LD (handled by dedicated JSON-LD parser)
    if (/\btype\s*=\s*["']?\s*application\/ld\+json/i.test(attrText)) continue;

    const rawBody = html.slice(openEnd + 1, closeStart).trim();
    if (!rawBody) continue;
    if (rawBody.length > MAX_HYDRATION_SCRIPT_CHARS) continue;
    if (totalCharsScanned + rawBody.length > MAX_TOTAL_HYDRATION_CHARS) continue;

    const isExplicitJsonScript =
      /\bid\s*=\s*["'](?:__NEXT_DATA__|__NUXT_DATA__)["']/i.test(attrText) ||
      /\btype\s*=\s*["']?\s*application\/(?:[a-z0-9.+-]+\+)?json/i.test(attrText);

    if (isExplicitJsonScript) {
      totalCharsScanned += rawBody.length;
      const parsed = parseJsonWithDepthCap(rawBody);
      if (parsed && typeof parsed === "object") {
        payloads.push(parsed);
      }
      continue;
    }

    // Inline JS assignment script: only inspect if it contains a hydration marker
    if (!rawBody.includes("__")) continue;
    HYDRATION_ASSIGNMENT_RE.lastIndex = 0;
    let assignMatch: RegExpExecArray | null;
    while (
      (assignMatch = HYDRATION_ASSIGNMENT_RE.exec(rawBody)) !== null &&
      payloads.length < MAX_HYDRATION_SCRIPTS_SCANNED
    ) {
      let rhsIdx = assignMatch.index + assignMatch[0].length;
      while (rhsIdx < rawBody.length && /\s/.test(rawBody[rhsIdx])) rhsIdx += 1;
      if (rhsIdx >= rawBody.length) continue;

      let jsonCandidate: string | null = null;
      if (rawBody.startsWith("JSON.parse(", rhsIdx)) {
        let argIdx = rhsIdx + "JSON.parse(".length;
        while (argIdx < rawBody.length && /\s/.test(rawBody[argIdx])) argIdx += 1;
        jsonCandidate = extractJsonParseStringArg(
          rawBody,
          argIdx,
          MAX_HYDRATION_SCRIPT_CHARS
        );
      } else if (rawBody[rhsIdx] === "{" || rawBody[rhsIdx] === "[") {
        jsonCandidate = sliceBalancedJsonLiteral(
          rawBody,
          rhsIdx,
          MAX_HYDRATION_SCRIPT_CHARS,
          MAX_HYDRATION_JSON_DEPTH
        );
      }
      if (!jsonCandidate) continue;
      totalCharsScanned += jsonCandidate.length;
      const parsed = parseJsonWithDepthCap(jsonCandidate);
      if (parsed && typeof parsed === "object") {
        payloads.push(parsed);
      }
    }
  }

  return payloads;
}

function parseAspectRatioValue(raw: unknown): number | null {
  if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) return raw;
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    const ratioMatch = /^(\d+(?:\.\d+)?)\s*[:/]\s*(\d+(?:\.\d+)?)$/.exec(trimmed);
    if (ratioMatch) {
      const a = Number.parseFloat(ratioMatch[1]);
      const b = Number.parseFloat(ratioMatch[2]);
      if (a > 0 && b > 0) return a / b;
    }
  }
  return null;
}

function extractDimensionsFromObjectOrUrl(
  obj: Record<string, unknown>,
  url: string
): { width: number; height: number } | null {
  const wNum = typeof obj.width === "number" ? obj.width : Number.parseInt(String(obj.width ?? ""), 10);
  const hNum = typeof obj.height === "number" ? obj.height : Number.parseInt(String(obj.height ?? ""), 10);
  if (Number.isFinite(wNum) && wNum > 0 && Number.isFinite(hNum) && hNum > 0) {
    return { width: wNum, height: hNum };
  }
  // Responsive fit transforms (e.g. sources[].transforms.fit: [200, 200])
  if (Array.isArray(obj.sources)) {
    for (const srcEntry of obj.sources) {
      if (!isPlainObject(srcEntry)) continue;
      const transforms = isPlainObject(srcEntry.transforms) ? srcEntry.transforms : null;
      const fit = transforms && Array.isArray(transforms.fit) ? transforms.fit : null;
      if (fit && fit.length === 2) {
        const fw = Number(fit[0]);
        const fh = Number(fit[1]);
        if (Number.isFinite(fw) && fw > 0 && Number.isFinite(fh) && fh > 0) {
          return { width: fw, height: fh };
        }
      }
    }
  }
  const urlDim = /[-_](\d{2,4})x(\d{2,4})(?:\.[a-z0-9]+)?(?:[?#].*)?$/i.exec(url);
  if (urlDim) {
    const w = Number.parseInt(urlDim[1], 10);
    const h = Number.parseInt(urlDim[2], 10);
    if (w > 0 && h > 0) return { width: w, height: h };
  }
  return null;
}

function pickBestUrlFromSrcset(rawSrcset: string, baseUrl: string): { url: string; width: number } | null {
  let best: { url: string; width: number } | null = null;
  // Parse srcset without splitting commas inside query/path transforms (e.g. `?fit=400,400 400w` or `w_200,c_fill`).
  const entryRe = /(?:^|,)\s*((?:https?:\/\/|\/)[^\s]+)(?:\s+(\d+)w|\s+\d+(?:\.\d+)?x)?(?=\s*(?:,|$))/gi;
  let match: RegExpExecArray | null;
  while ((match = entryRe.exec(rawSrcset)) !== null) {
    const rawCandidate = match[1].replace(/,+$/, "");
    const safe = resolveSafePublicImageUrl(rawCandidate, baseUrl);
    if (!safe) continue;
    const width = match[2] ? Number.parseInt(match[2], 10) : 0;
    if (!best || (width > best.width && width <= 1200)) {
      best = { url: safe, width };
    }
  }
  return best;
}

function extractRichTextBio(value: unknown, depth = 0): string | null {
  if (depth > 5 || value === null || value === undefined) return null;
  if (typeof value === "string") {
    const cleaned = stripTags(value);
    return cleaned.length >= 4 ? cleaned : null;
  }
  if (Array.isArray(value)) {
    const parts: string[] = [];
    for (const item of value.slice(0, 12)) {
      const text = extractRichTextBio(item, depth + 1);
      if (text) parts.push(text);
    }
    const joined = parts.join(" ").replace(/\s+/g, " ").trim();
    return joined.length >= 4 ? joined : null;
  }
  if (isPlainObject(value)) {
    // Prefer plaintext / extended / default prose over raw HTML if multiple representations exist
    for (const key of ["plaintext", "plainText", "extended", "default", "text", "html", "content", "value", "markdown"]) {
      if (typeof value[key] === "string" && value[key].trim()) {
        const cleaned = stripTags(value[key] as string);
        if (cleaned.length >= 4) return cleaned;
      }
    }
    if (Array.isArray(value.children)) {
      return extractRichTextBio(value.children, depth + 1);
    }
  }
  return null;
}

function sanitizeHydrationBioCandidate(raw: string | null, targetNormName: string): string | null {
  if (!raw) return null;
  const cleaned = stripTags(raw);
  if (cleaned.length < 15) return null;
  if (/^https?:\/\//i.test(cleaned)) return null;
  if (cleaned.startsWith("{") || cleaned.startsWith("[")) return null;
  if (BOILERPLATE_BIO_RE.test(cleaned)) return null;
  const folded = foldPersonName(cleaned);
  if (!folded || (targetNormName && folded === targetNormName)) return null;
  if (
    targetNormName &&
    (folded.startsWith(`${targetNormName} |`) || folded.startsWith(`${targetNormName} -`))
  ) {
    return null;
  }
  return cleaned.length > 500 ? `${cleaned.slice(0, 497).trimEnd()}...` : cleaned;
}

function normalizeSocialUrlFromField(
  fieldKey: string,
  rawValue: string,
  baseUrl: string
): string | null {
  const val = rawValue.trim();
  if (!val || /^mailto:|^tel:/i.test(val)) return null;
  const lowKey = fieldKey.toLowerCase();

  // Direct URL value
  if (/^https?:\/\//i.test(val)) {
    const validated = validateSafePublicHttpUrl(val);
    if (!validated.ok) return null;
    const host = validated.url.hostname.toLowerCase().replace(/^www\./, "").replace(/^mobile\./, "");
    const segments = validated.url.pathname.split("/").filter(Boolean);
    if (host === "twitter.com" || host === "x.com") {
      if (segments.length !== 1) return null;
      const handle = segments[0].replace(/^@+/, "");
      if (!/^[A-Za-z0-9_]{1,15}$/.test(handle) || RESERVED_TWITTER_HANDLES.has(handle.toLowerCase())) {
        return null;
      }
      return `https://x.com/${handle}`;
    }
    if (host === "bsky.app") {
      if (segments.length === 2 && segments[0] === "profile" && /^[A-Za-z0-9._:-]+$/.test(segments[1])) {
        return `https://bsky.app/profile/${segments[1].toLowerCase()}`;
      }
      return null;
    }
    if (host === "github.com") {
      if (
        segments.length === 1 &&
        !RESERVED_GITHUB_PATHS.has(segments[0].toLowerCase()) &&
        /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/.test(segments[0])
      ) {
        return `https://github.com/${segments[0]}`;
      }
      return null;
    }
    if (
      !EXCLUDED_MASTODON_HOSTS.has(host) &&
      segments.length === 1 &&
      segments[0].startsWith("@") &&
      /^@[A-Za-z0-9_.-]{1,64}$/.test(segments[0])
    ) {
      return `${validated.url.origin}/${segments[0]}`;
    }
    return null;
  }

  // Handle-only values on explicitly named social fields
  const cleanHandle = val.replace(/^@+/, "").trim();
  if (lowKey === "twitter" || lowKey === "x" || lowKey === "twitterhandle" || lowKey === "twitter_handle") {
    if (/^[A-Za-z0-9_]{1,15}$/.test(cleanHandle) && !RESERVED_TWITTER_HANDLES.has(cleanHandle.toLowerCase())) {
      return `https://x.com/${cleanHandle}`;
    }
  }
  if (lowKey === "bluesky" || lowKey === "bsky" || lowKey === "blueskyhandle" || lowKey === "bluesky_handle") {
    if (/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/i.test(cleanHandle)) {
      return `https://bsky.app/profile/${cleanHandle.toLowerCase()}`;
    }
  }
  if (lowKey === "github" || lowKey === "githubusername" || lowKey === "github_username") {
    if (
      /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/.test(cleanHandle) &&
      !RESERVED_GITHUB_PATHS.has(cleanHandle.toLowerCase())
    ) {
      return `https://github.com/${cleanHandle}`;
    }
  }
  if (lowKey === "mastodon" && cleanHandle.includes("@")) {
    const parts = cleanHandle.split("@").filter(Boolean);
    if (parts.length === 2) {
      const candidate = `https://${parts[1]}/@${parts[0]}`;
      return normalizeSocialUrlFromField("mastodon", candidate, baseUrl);
    }
  }
  return null;
}

interface ScoredAvatarCandidate {
  url: string;
  score: number;
}

interface ScoredBioCandidate {
  text: string;
  score: number;
}

/**
 * Extracts author portrait URL, biography, and author-scoped social links from
 * inline `<script>` SPA hydration JSON payloads (`__NEXT_DATA__`, `application/json`,
 * `window.__PRELOADED_STATE__`, `window.__INITIAL_STATE__`, React component trees,
 * and 1-level stringified GraphQL cache entries).
 */
export function extractAuthorHydrationSignalsFromHtml(
  html: string,
  baseUrl: string,
  authorNameHint?: string | null,
  excludedUrls: ReadonlyArray<string | null | undefined> = []
): AuthorHydrationSignals {
  const empty: AuthorHydrationSignals = { avatarUrl: null, bio: null, sameAs: [] };
  if (!html || !baseUrl) return empty;

  const targetNormName = foldPersonName(authorNameHint);
  const targetSlug = nameToSlug(targetNormName);
  const targetTokens = targetNormName.split(" ").filter((t) => t.length >= 3);
  const pageAuthorPath = extractCanonicalAuthorPath(baseUrl);
  const effectiveSlug = targetSlug || pageAuthorPath?.slug || "";

  // Fail closed when neither author name nor canonical author profile URL is available
  if (!targetNormName && !pageAuthorPath) return empty;

  const excludedSet = new Set<string>(
    excludedUrls
      .filter((u): u is string => typeof u === "string" && Boolean(u.trim()))
      .map((u) => u.trim().toLowerCase())
  );

  const payloads = extractHydrationJsonPayloads(html);
  if (payloads.length === 0) return empty;

  // Step 1: Locate all target-author-matching object scopes across hydration payloads
  interface MatchedScope {
    root: Record<string, unknown>;
    matchScore: number;
    isExplicitAuthorScope: boolean;
  }
  const matchedScopes: MatchedScope[] = [];
  const seenScopeRoots = new Set<object>();
  let totalNodesVisited = 0;
  let nestedParseCount = 0;

  const scoreAuthorNodeMatch = (
    obj: Record<string, unknown>,
    keyInParent: string | null
  ): { score: number; matchedAuthorUrl: boolean } => {
    if (isArticleOrPostContainer(obj, baseUrl)) return { score: 0, matchedAuthorUrl: false };
    if (nodeConflictsWithTarget(obj, targetNormName, effectiveSlug, baseUrl, pageAuthorPath)) {
      return { score: 0, matchedAuthorUrl: false };
    }

    const identity = extractNodePersonIdentity(obj, baseUrl);
    let score = 0;
    let matchedAuthorUrl = false;

    if (targetNormName && identity.names.includes(targetNormName)) {
      score += 100;
    }

    if (
      pageAuthorPath &&
      identity.authorPaths.some((p) => p.path === pageAuthorPath.path || p.slug === pageAuthorPath.slug)
    ) {
      score += 85;
      matchedAuthorUrl = true;
    } else if (
      effectiveSlug &&
      identity.authorPaths.some((p) => p.slug === effectiveSlug)
    ) {
      score += 80;
      matchedAuthorUrl = true;
    }

    // Slug match only boosts or qualifies when corroborated by author-entity shape
    if (score === 0 && effectiveSlug && typeof obj.slug === "string") {
      const objSlug = foldPersonName(obj.slug).replace(/\s+/g, "-");
      const hasAuthorShape =
        "avatar" in obj ||
        "headshot" in obj ||
        "profileImage" in obj ||
        "bio" in obj ||
        "longBio" in obj ||
        "dangerousBio" in obj ||
        (typeof obj.__typename === "string" && /author|person|contributor|profile/i.test(obj.__typename));
      if (objSlug === effectiveSlug && hasAuthorShape) {
        score += 80;
      }
    }

    if (score === 0) return { score: 0, matchedAuthorUrl: false };

    // Reject bare article/card objects that only carry a byline foreign-key (`authorName`) alongside
    // an article headline (`title`) or lead image (`lede`) without any explicit author-entity markers.
    if (
      identity.matchedOnlyBylineKey &&
      !hasExplicitAuthorMarker(obj, keyInParent) &&
      ("title" in obj || "lede" in obj)
    ) {
      return { score: 0, matchedAuthorUrl: false };
    }

    for (const typeKey of ["__typename", "type", "contentType"]) {
      const val = obj[typeKey];
      if (typeof val === "string" && /(?:author|person|contributor|profile|staff|writer)/i.test(val)) {
        score += 20;
        break;
      }
    }
    return { score, matchedAuthorUrl };
  };

  const resolveScopeRoot = (
    matchedObj: Record<string, unknown>,
    parentObj: Record<string, unknown> | null,
    keyInParent: string | null,
    parentKey: string | null
  ): { root: Record<string, unknown>; rootKey: string | null } => {
    if (!parentObj || !keyInParent) return { root: matchedObj, rootKey: keyInParent };
    if (isGenericPageOrArticleContainer(parentObj, parentKey, baseUrl)) {
      return { root: matchedObj, rootKey: keyInParent };
    }
    if (nodeConflictsWithTarget(parentObj, targetNormName, effectiveSlug, baseUrl, pageAuthorPath)) {
      return { root: matchedObj, rootKey: keyInParent };
    }
    const lowKey = keyInParent.toLowerCase();
    // Component wrapper lifting (e.g. `{ name: "author-partial", config: { ... }, children: [image, html] }`)
    if (lowKey === "config" || lowKey === "props" || lowKey === "attributes") {
      const isAuthorComponent =
        typeof parentObj.name === "string" &&
        isLikelyComponentTag(parentObj.name, parentObj) &&
        /(?:author|profile|contributor|bio|writer|byline|staff|person)/i.test(parentObj.name) &&
        (Array.isArray(parentObj.children) || hasExplicitAuthorMarker(parentObj, parentKey));
      const hasAuthorWrapperShape =
        hasExplicitAuthorMarker(parentObj, parentKey) &&
        (Array.isArray(parentObj.children) ||
          "image" in parentObj ||
          "avatar" in parentObj ||
          "headshot" in parentObj ||
          "lede" in parentObj ||
          "bio" in parentObj);
      if (isAuthorComponent || hasAuthorWrapperShape) {
        return { root: parentObj, rootKey: parentKey };
      }
      return { root: matchedObj, rootKey: keyInParent };
    }
    // Nested profile containers (e.g. `contributor: { header: { name, url }, lede: { ... }, bio: "..." }`):
    // Never lift into generic `pageProps` or article objects — require explicit author-entity markers on `parentObj`.
    if (
      lowKey === "header" ||
      lowKey === "profile" ||
      lowKey === "meta" ||
      lowKey === "info" ||
      lowKey === "details" ||
      lowKey === "data"
    ) {
      if (Object.keys(parentObj).length <= 15 && hasExplicitAuthorMarker(parentObj, parentKey)) {
        if (
          (lowKey === "meta" || lowKey === "info" || lowKey === "details" || lowKey === "data") &&
          !hasStrongAuthorTypeOrKey(parentObj, parentKey)
        ) {
          return { root: matchedObj, rootKey: keyInParent };
        }
        return { root: parentObj, rootKey: parentKey };
      }
    }
    return { root: matchedObj, rootKey: keyInParent };
  };

  const tokenHintsForNestedJson = [
    ...(targetTokens.length > 0 ? [targetTokens[targetTokens.length - 1]] : []),
    ...(/[^\u0000-\u007F]/.test(targetNormName) && targetNormName.length >= 2 ? [targetNormName] : []),
    ...(effectiveSlug && effectiveSlug.length >= 2 ? [effectiveSlug] : []),
  ].filter((t) => t.length >= 2);

  const searchNode = (
    node: unknown,
    parentObj: Record<string, unknown> | null,
    keyInParent: string | null,
    parentKey: string | null,
    depth: number,
    allowNestedJsonParse: boolean
  ): void => {
    if (depth > MAX_HYDRATION_JSON_DEPTH || totalNodesVisited >= MAX_HYDRATION_NODES_VISITED) {
      return;
    }
    if (node === null || node === undefined) return;

    // Bounded 1-level stringified GraphQL cache support (e.g. urqlState.*.data)
    if (typeof node === "string") {
      if (
        allowNestedJsonParse &&
        nestedParseCount < MAX_NESTED_JSON_PARSE_CALLS &&
        node.length >= 20 &&
        node.length <= MAX_NESTED_JSON_STRING_CHARS
      ) {
        const trimmed = node.trim();
        if (trimmed.startsWith("{") || trimmed.startsWith("[")) {
          const lower = trimmed.toLowerCase();
          if (
            tokenHintsForNestedJson.length === 0 ||
            tokenHintsForNestedJson.some((tok) => lower.includes(tok))
          ) {
            nestedParseCount += 1;
            const nestedParsed = parseJsonWithDepthCap(trimmed);
            if (nestedParsed && typeof nestedParsed === "object") {
              searchNode(nestedParsed, null, null, null, depth + 1, false);
            }
          }
        }
      }
      return;
    }

    if (typeof node !== "object") return;
    totalNodesVisited += 1;

    if (Array.isArray(node)) {
      for (let i = 0; i < node.length; i += 1) {
        if (totalNodesVisited >= MAX_HYDRATION_NODES_VISITED) break;
        searchNode(node[i], null, null, null, depth + 1, allowNestedJsonParse);
      }
      return;
    }

    const obj = node as Record<string, unknown>;
    const { score: matchScore, matchedAuthorUrl } = scoreAuthorNodeMatch(obj, keyInParent);
    if (matchScore >= 80) {
      const { root: scopeRoot, rootKey } = resolveScopeRoot(obj, parentObj, keyInParent, parentKey);
      if (!seenScopeRoots.has(scopeRoot)) {
        seenScopeRoots.add(scopeRoot);
        const isExplicitAuthorScope =
          matchedAuthorUrl ||
          hasExplicitAuthorMarker(scopeRoot, rootKey) ||
          hasExplicitAuthorMarker(obj, keyInParent) ||
          Boolean(pageAuthorPath && !isArticleOrPostContainer(scopeRoot, baseUrl));
        matchedScopes.push({ root: scopeRoot, matchScore, isExplicitAuthorScope });
      }
    }

    for (const [k, v] of Object.entries(obj)) {
      if (totalNodesVisited >= MAX_HYDRATION_NODES_VISITED) break;
      searchNode(v, obj, k, keyInParent, depth + 1, allowNestedJsonParse);
    }
  };

  for (const payload of payloads) {
    if (totalNodesVisited >= MAX_HYDRATION_NODES_VISITED) break;
    searchNode(payload, null, null, null, 0, true);
  }

  if (matchedScopes.length === 0) return empty;

  // Step 2: Within each matched author scope, extract portrait, bio, and social sameAs
  let bestAvatar: ScoredAvatarCandidate | null = null;
  let bestBio: ScoredBioCandidate | null = null;
  const sameAsSet = new Set<string>();

  const considerAvatarUrl = (
    rawUrl: string,
    keyPath: string,
    contextObj: Record<string, unknown>,
    matchScore: number,
    explicitWidth?: number
  ) => {
    const safeUrl = resolveSafePublicImageUrl(rawUrl, baseUrl);
    if (!safeUrl) return;
    if (excludedSet.has(safeUrl.toLowerCase())) return;
    if (isLikelyLogoOrIconUrl(safeUrl)) return;
    // Reject obvious HTML/article page links masquerading in a generic `url` property
    if (isDatedOrHtmlArticleUrl(safeUrl, baseUrl)) {
      return;
    }

    const altRaw =
      (typeof contextObj.alt === "string" && contextObj.alt) ||
      (typeof contextObj.altText === "string" && contextObj.altText) ||
      (typeof contextObj.alt_text === "string" && contextObj.alt_text) ||
      "";
    const altLower = altRaw.trim().toLowerCase();
    if (altLower && NON_PORTRAIT_ALT_RE.test(altLower)) return;

    // Aspect ratio & dimension guards (reject tiny icons and wide banners!)
    const declaredAspect = parseAspectRatioValue(contextObj.aspectRatio ?? contextObj.aspect_ratio);
    if (declaredAspect !== null && (declaredAspect > 1.75 || declaredAspect < 0.45)) {
      return;
    }
    const rawWidth =
      typeof contextObj.width === "number"
        ? contextObj.width
        : Number.parseInt(String(contextObj.width ?? ""), 10);
    const declaredWidth = Number.isFinite(rawWidth) && rawWidth > 0 ? rawWidth : 0;
    const dims =
      extractDimensionsFromObjectOrUrl(contextObj, safeUrl) ??
      (declaredWidth > 0 && declaredAspect !== null
        ? { width: declaredWidth, height: Math.max(1, Math.round(declaredWidth / declaredAspect)) }
        : null);
    if (dims) {
      if (dims.width <= 32 || dims.height <= 32) return;
      const ratio = dims.width / dims.height;
      if (ratio > 1.75 || ratio < 0.45) return;
    }

    let score = 50 + Math.min(25, Math.floor((matchScore - 80) / 2));
    if (DEDICATED_PORTRAIT_KEY_RE.test(keyPath)) score += 35;

    const imageSizeStr = typeof contextObj.imageSize === "string" ? contextObj.imageSize.toLowerCase() : "";
    const isSquareOrPortrait =
      imageSizeStr === "square" ||
      imageSizeStr === "portrait" ||
      (declaredAspect !== null && declaredAspect >= 0.65 && declaredAspect <= 1.45) ||
      Boolean(
        dims &&
          Math.min(dims.width, dims.height) >= 80 &&
          dims.width / dims.height >= 0.65 &&
          dims.width / dims.height <= 1.45
      );
    if (isSquareOrPortrait) score += 20;

    if (altLower) {
      const foldedAlt = foldPersonName(altLower);
      if (
        (targetNormName && foldedAlt.includes(targetNormName)) ||
        (targetTokens.length > 0 && targetTokens.some((tok) => foldedAlt.includes(tok))) ||
        /\b(?:portrait|headshot|head\s+shot|avatar|photo)\b/i.test(altLower)
      ) {
        score += 20;
      }
    }

    const urlLower = safeUrl.toLowerCase();
    const basenameLower = urlLower.split("?")[0].split("/").pop() || "";
    if (/(?:book[-_]?cover|banner|illustration|diagram|screenshot|infographic|hero)/i.test(basenameLower)) {
      score -= 40;
    }
    if (targetTokens.length > 0 && targetTokens.some((tok) => urlLower.includes(tok))) {
      score += 15;
    }

    // Prefer canonical `src`/`url` over resized `srcset` URLs when both exist on the same object
    if (!keyPath.toLowerCase().endsWith(".srcset") && keyPath.toLowerCase() !== "srcset") {
      score += 5;
    }

    // Prefer clean portrait resolution (e.g. 180-1200px) over tiny thumbnails when multiple responsive renditions exist
    const effectiveWidth = explicitWidth ?? dims?.width ?? declaredWidth;
    if (effectiveWidth >= 180 && effectiveWidth <= 1200) {
      score += 8 + Math.min(6, Math.floor(effectiveWidth / 200));
    } else if (effectiveWidth > 0 && effectiveWidth < 80) {
      score -= 10;
    }

    if (score >= 55 && (!bestAvatar || score > bestAvatar.score)) {
      bestAvatar = { url: safeUrl, score };
    }
  };

  const considerBioText = (raw: string | null, priorityScore: number) => {
    const cleaned = sanitizeHydrationBioCandidate(raw, targetNormName);
    if (!cleaned) return;
    const lengthBonus = cleaned.length >= 60 ? 20 : cleaned.length >= 30 ? 10 : 0;
    const score = priorityScore + lengthBonus;
    if (!bestBio || score > bestBio.score) {
      bestBio = { text: cleaned, score };
    }
  };

  const inspectScopedNode = (
    node: unknown,
    keyPath: string,
    currentKey: string | null,
    depth: number,
    matchScore: number,
    budget: { visited: number },
    inImageContext: boolean,
    inBioContext: boolean,
    isExplicitAuthorScope: boolean
  ): void => {
    if (depth > MAX_SCOPED_DEPTH || budget.visited >= MAX_SCOPED_NODES) return;
    if (node === null || node === undefined || typeof node !== "object") return;
    budget.visited += 1;

    if (Array.isArray(node)) {
      for (let i = 0; i < node.length && i < 40; i += 1) {
        if (budget.visited >= MAX_SCOPED_NODES) break;
        inspectScopedNode(
          node[i],
          keyPath,
          currentKey,
          depth + 1,
          matchScore,
          budget,
          inImageContext,
          inBioContext,
          isExplicitAuthorScope
        );
      }
      return;
    }

    const obj = node as Record<string, unknown>;
    if (depth > 0) {
      if (isGenericPageOrArticleContainer(obj, currentKey, baseUrl)) return;
      if (nodeConflictsWithTarget(obj, targetNormName, effectiveSlug, baseUrl, pageAuthorPath)) return;
      // Prune wrapped sibling staff/article components whose identity sits in `config`/`props`/`header`/`meta`
      for (const subKey of ["config", "props", "attributes", "header", "meta"]) {
        const sub = obj[subKey];
        if (
          isPlainObject(sub) &&
          (isArticleOrPostContainer(sub, baseUrl) ||
            nodeConflictsWithTarget(sub, targetNormName, effectiveSlug, baseUrl, pageAuthorPath))
        ) {
          return;
        }
      }
    }

    const componentTag =
      typeof obj.name === "string" && isLikelyComponentTag(obj.name, obj)
        ? obj.name.toLowerCase()
        : "";
    const isImageComponent = componentTag === "image" || componentTag === "img" || componentTag === "avatar" || componentTag === "portrait";
    const isHtmlBioComponent = componentTag === "html" || componentTag === "bio" || componentTag === "rich-text" || componentTag === "author-bio";
    const localImageContext = inImageContext || isImageComponent;
    const localBioContext = inBioContext || isHtmlBioComponent;
    const inDirectAuthorScope =
      depth === 0 || (currentKey !== null && DIRECT_AUTHOR_SUBCONTAINER_KEYS.has(currentKey.toLowerCase()));

    // Structured social link object `{ network: "twitter", handle: "..." }`
    if (typeof obj.network === "string" && typeof obj.handle === "string") {
      const socialUrl = normalizeSocialUrlFromField(obj.network, obj.handle, baseUrl);
      if (socialUrl) sameAsSet.add(socialUrl);
    }

    for (const [k, v] of Object.entries(obj)) {
      if (budget.visited >= MAX_SCOPED_NODES) break;
      const low = k.toLowerCase();
      if (isNonAuthorSubtreeKey(k)) continue;
      if (NON_PORTRAIT_IMAGE_KEYS.has(low)) continue;
      // `lede` is only an author portrait on direct explicit author/contributor scopes (never nested article lead photos)
      if (low === "lede" && (!isExplicitAuthorScope || !inDirectAuthorScope)) continue;

      const nextPath = keyPath ? `${keyPath}.${k}` : k;

      // 1. Author-scoped social links (`sameAs` / `same_as` handles both string and array)
      if (low === "sameas" || low === "same_as") {
        const list = Array.isArray(v) ? v : typeof v === "string" ? [v] : [];
        for (const entry of list) {
          if (typeof entry === "string") {
            const socialUrl = normalizeSocialUrlFromField("sameAs", entry, baseUrl);
            if (socialUrl) sameAsSet.add(socialUrl);
          }
        }
        continue;
      }
      if (typeof v === "string" && v.trim()) {
        if (
          low === "twitter" ||
          low === "x" ||
          low === "twitterhandle" ||
          low === "twitter_handle" ||
          low === "bluesky" ||
          low === "bsky" ||
          low === "blueskyhandle" ||
          low === "bluesky_handle" ||
          low === "mastodon" ||
          low === "github" ||
          low === "githubusername" ||
          low === "github_username"
        ) {
          const socialUrl = normalizeSocialUrlFromField(low, v, baseUrl);
          if (socialUrl) sameAsSet.add(socialUrl);
        }
      }

      // 2. Bio extraction (primary > secondary > role fallback)
      if (BIO_PRIMARY_KEYS.has(low)) {
        considerBioText(extractRichTextBio(v), 100);
        continue;
      }
      if (BIO_SECONDARY_KEYS.has(low)) {
        if (low === "content" || low === "html" || low === "body") {
          if (localBioContext || keyPath.toLowerCase().includes("bio") || keyPath.toLowerCase().includes("html")) {
            considerBioText(extractRichTextBio(v), 95);
          }
        } else {
          considerBioText(extractRichTextBio(v), 80);
        }
        continue;
      }
      if (BIO_ROLE_KEYS.has(low) && typeof v === "string") {
        // Role/jobTitle is only a low-priority fallback on direct explicit author scopes (never nested article headlines)
        if (
          low !== "title" ||
          (isExplicitAuthorScope && inDirectAuthorScope && v.trim().length <= 80 && !v.includes("?"))
        ) {
          considerBioText(v, 40);
        }
        continue;
      }

      // 3. Portrait image extraction
      if (typeof v === "string" && v.trim()) {
        if (low === "srcset" && localImageContext) {
          const hasCanonicalSrc =
            (typeof obj.src === "string" && obj.src.trim() && !obj.src.trim().toLowerCase().startsWith("data:")) ||
            (typeof obj.url === "string" && obj.url.trim() && !obj.url.trim().toLowerCase().startsWith("data:"));
          if (hasCanonicalSrc) continue;
          const bestSrc = pickBestUrlFromSrcset(v, baseUrl);
          if (bestSrc) {
            considerAvatarUrl(bestSrc.url, nextPath, obj, matchScore, bestSrc.width);
          }
          continue;
        }
        if (
          IMAGE_URL_FIELD_KEYS.has(low) &&
          (localImageContext ||
            DEDICATED_PORTRAIT_KEY_RE.test(nextPath) ||
            (low !== "url" && low !== "src"))
        ) {
          // Never confuse an author profile page URL (`/author/jane-doe/`) with an image URL
          const isExplicitImageExt = /\.(?:jpg|jpeg|png|webp|avif|gif)(?:[?#].*)?$/i.test(v);
          const isDedicatedAvatarUrlKey =
            low !== "url" || localImageContext || DEDICATED_PORTRAIT_KEY_RE.test(keyPath);
          if (isDedicatedAvatarUrlKey && (isExplicitImageExt || localImageContext || DEDICATED_PORTRAIT_KEY_RE.test(nextPath))) {
            if (!extractCanonicalAuthorPath(v, baseUrl)) {
              considerAvatarUrl(v, nextPath, obj, matchScore);
            }
          }
          continue;
        }
      }

      // 4. Recurse into safe child containers
      if (v && typeof v === "object") {
        const childImageContext =
          localImageContext || IMAGE_CONTAINER_KEYS.has(low) || DEDICATED_PORTRAIT_KEY_RE.test(low);
        inspectScopedNode(
          v,
          nextPath,
          k,
          depth + 1,
          matchScore,
          budget,
          childImageContext,
          localBioContext,
          isExplicitAuthorScope
        );
      }
    }
  };

  for (const scope of matchedScopes) {
    inspectScopedNode(
      scope.root,
      "",
      null,
      0,
      scope.matchScore,
      { visited: 0 },
      false,
      false,
      scope.isExplicitAuthorScope
    );
  }

  return {
    avatarUrl: bestAvatar ? (bestAvatar as ScoredAvatarCandidate).url : null,
    bio: bestBio ? (bestBio as ScoredBioCandidate).text : null,
    sameAs: Array.from(sameAsSet),
  };
}
