"""Generic, bounded, D9-compliant SPA `<script>` Hydration JSON extractor (Django parity).

Strictly signal-driven (AGENTS.md D9, ADR-0012, ADR-0020):
  - ZERO hardcoded publisher domains, site CSS selectors, or CDN heuristics.
  - Enforces strict script byte, cumulative char, JSON depth, node-visit, and nested-parse
    budgets to prevent ReDoS / memory exhaustion.
  - Scopes portrait, bio, and social links strictly to the object or single-entity
    component wrapper matching the target author's normalized name or canonical profile path.
  - Rejects logos, favicons, SVGs, data URIs, tiny icons, wide banners, SSRF/private URLs,
    article cards, sibling staff portraits, and cookie/navigation boilerplate.
"""

from __future__ import annotations

import html as html_lib
import json
import re
import unicodedata
from typing import Any
from urllib.parse import unquote, urljoin, urlsplit

from apps.extraction.security import UnsafeURLError, assert_safe_public_url

MAX_HYDRATION_SCRIPT_CHARS = 1_200_000
MAX_TOTAL_HYDRATION_CHARS = 2_000_000
MAX_HYDRATION_SCRIPTS_SCANNED = 24
MAX_HYDRATION_JSON_DEPTH = 24
MAX_HYDRATION_NODES_VISITED = 25_000
_MAX_NESTED_JSON_PARSE_CALLS = 8
_MAX_NESTED_JSON_STRING_CHARS = 250_000
_MAX_SCOPED_DEPTH = 6
_MAX_SCOPED_NODES = 600

_AUTHOR_PROFILE_PATH_RE = re.compile(
    r"(?:^|/)(?:author|authors|profile|profiles|writer|writers|contributor|contributors|"
    r"columnist|columnists|staff|people|journalist|journalists|by|users)/([^/?#]+)/?$",
    re.IGNORECASE,
)
_STATIC_ASSET_EXT_RE = re.compile(
    r"\.(?:jpg|jpeg|png|webp|avif|gif|svg|ico|css|js|mjs|json|xml|pdf|mp3|mp4|woff2?)$",
    re.IGNORECASE,
)
_HYDRATION_ASSIGNMENT_RE = re.compile(
    r"(?:(?:window|self|globalThis)\s*(?:\.\s*__[A-Za-z0-9_]{3,48}|\[\s*[\"']__[A-Za-z0-9_]{3,48}[\"']\s*\])|"
    r"(?:var|let|const)\s+__(?:PRELOADED_STATE|INITIAL_STATE|INITIAL_DATA|APP_STATE|REDUX_STATE|"
    r"APOLLO_STATE|NEXT_DATA|NUXT_DATA|PAGE_DATA|BOOTSTRAP)__)\s*=\s*"
)
_TRACKING_OR_DECORATIVE_IMG_RE = re.compile(
    r"(?:1x1|spacer|pixel|beacon|feedburner|doubleclick|googlesyndication|"
    r"gravatar\.com/avatar/000|/stat\?|/track\?|/blank\.(?:gif|png))",
    re.IGNORECASE,
)
_FAVICON_OR_TINY_ICON_RE = re.compile(
    r"(?:/(?:favicons?|icons?|sprites?)/|(?:^|/)(?:favicon|apple-touch-icon|site-icon|mstile|"
    r"mask-icon|android-chrome|safari-pinned)(?:[-_.\d@a-z]*)\.[a-z0-9]{2,5}(?:[?#].*)?$|"
    r"-(?:16|24|32|48)x(?:16|24|32|48)\.[a-z0-9]+(?:[?#].*)?$|\.(?:ico|svg)(?:[?#].*)?$)",
    re.IGNORECASE,
)
_GENERIC_LOGO_OR_FALLBACK_RE = re.compile(
    r"(?:/(?:logos?|brand-assets?)/|(?:^|[/_.-])(?:logo|wordmark|masthead|brand-mark|"
    r"default[-_.]?og|og[-_.]?default|social[-_.]?default|share[-_.]?default|"
    r"default[-_.]?avatar|placeholder)(?:[/_.-]|$))",
    re.IGNORECASE,
)
_NON_PORTRAIT_ALT_RE = re.compile(
    r"\b(?:logo|wordmark|favicon|icon|banner|advertisement|sponsor|newsletter)\b",
    re.IGNORECASE,
)
_BOILERPLATE_BIO_RE = re.compile(
    r"(?:\b(?:we\s+use\s+cookies|accept\s+(?:all\s+)?cookies|cookie\s+(?:policy|settings|preferences)|"
    r"privacy\s+policy|terms\s+of\s+(?:service|use)|all\s+rights\s+reserved|"
    r"skip\s+to\s+(?:main\s+)?content|javascript\s+is\s+required|"
    r"sign\s+up\s+for\s+(?:our\s+)?newsletter|subscribe\s+(?:now|today|to\s+our)|"
    r"already\s+a\s+subscriber|do\s+not\s+sell\s+my\s+(?:personal\s+)?info)\b|"
    r"^(?:all\s+)?(?:articles|stories|posts|essays|columns|latest(?:\s+\w+)?|archive|"
    r"author\s+archive|read\s+(?:the\s+)?latest)\s+(?:written\s+)?(?:by|for|from)\b)",
    re.IGNORECASE,
)
_DEDICATED_PORTRAIT_KEY_RE = re.compile(
    r"(?:avatar|portrait|headshot|profile[-_]?(?:image|photo|pic)|author[-_]?(?:image|photo|pic)|photo|lede|square)",
    re.IGNORECASE,
)
_SRCSET_ENTRY_RE = re.compile(
    r"(?:^|,)\s*((?:https?://|/)[^\s]+)(?:\s+(\d+)w|\s+\d+(?:\.\d+)?x)?(?=\s*(?:,|$))",
    re.IGNORECASE,
)

_PERSON_NAME_KEYS = (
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
)
_STRICT_PERSON_NAME_KEYS = frozenset(k.lower() for k in _PERSON_NAME_KEYS if k != "name")
_AUTHOR_URL_KEYS = (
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
)
_ARTICLE_CONTAINER_KEYS = frozenset(
    {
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
    }
)
_SKIP_SUBTREE_KEYS = frozenset(
    {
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
    }
)
_DIRECT_AUTHOR_SUBCONTAINER_KEYS = frozenset(
    {
        "header",
        "profile",
        "config",
        "props",
        "attributes",
        "identity",
        "author",
        "contributor",
        "person",
    }
)
_RASTER_IMAGE_PATH_EXT_RE = re.compile(r"\.(?:jpg|jpeg|png|webp|avif|gif)$", re.IGNORECASE)
_DATED_MEDIA_PATH_PREFIX_RE = re.compile(
    r"(?:^|/)(?:wp-content/uploads|uploads|images?|photos?|media|assets)/(?:19|20)\d{2}/\d{2}/",
    re.IGNORECASE,
)


def _is_non_author_subtree_key(raw_key: str) -> bool:
    low = raw_key.lower()
    if low in _SKIP_SUBTREE_KEYS:
        return True
    if re.search(r"(?:articles?|stor(?:y|ies)|posts?|entr(?:y|ies)|promos?|newsletters?)$", low):
        return True
    if re.search(r"cards?$", low) and not re.match(r"^(?:author|profile|contributor|bio|writer|person)[_-]?cards?$", low):
        return True
    return False
_PERSON_STRONG_CONTEXT_KEYS = frozenset(
    {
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
    }
)
_AUTHOR_URL_CONFLICT_KEYS = frozenset(
    {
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
    }
)
_GENERIC_NON_AUTHOR_CONTAINER_KEYS = frozenset(
    {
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
    }
)
_PAGE_OR_COLLECTION_WRAPPER_KEYS = frozenset(
    {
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
    }
)
_EXPLICIT_AUTHOR_CONTAINER_KEYS = frozenset(
    {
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
    }
)
_AUTHOR_ONLY_ENTITY_FIELDS = frozenset(
    {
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
    }
)
_GENERIC_SINGLE_WORD_LABELS = frozenset(
    {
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
    }
)
_BYLINE_ONLY_NAME_KEYS = frozenset(
    {
        "authorname",
        "author_name",
        "bylinename",
        "byline_name",
        "contributorname",
        "contributor_name",
    }
)
_NON_PORTRAIT_IMAGE_KEYS = frozenset(
    {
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
    }
)
_IMAGE_URL_FIELD_KEYS = frozenset(
    {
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
    }
)
_IMAGE_CONTAINER_KEYS = frozenset(
    {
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
    }
)
_BIO_PRIMARY_KEYS = frozenset(
    {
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
    }
)
_BIO_SECONDARY_KEYS = frozenset(
    {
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
    }
)
_BIO_ROLE_KEYS = frozenset({"title", "jobtitle", "job_title", "role", "position", "bylinetitle", "byline_title"})
_COMPONENT_TAG_NAMES = frozenset(
    {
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
    }
)
_RESERVED_TWITTER_HANDLES = frozenset(
    {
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
    }
)
_RESERVED_GITHUB_PATHS = frozenset(
    {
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
    }
)
_EXCLUDED_MASTODON_HOSTS = frozenset(
    {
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
    }
)


def _strip_tags(raw: str) -> str:
    text = re.sub(r"<[^>]+>", " ", raw or "")
    return re.sub(r"\s+", " ", html_lib.unescape(text)).strip()


def _fold_person_name(raw: str) -> str:
    cleaned = _strip_tags(raw)
    if not cleaned:
        return ""
    decomposed = unicodedata.normalize("NFKD", cleaned)
    ascii_folded = "".join(ch for ch in decomposed if unicodedata.category(ch) != "Mn")
    lowered = ascii_folded.lower().lstrip("@")
    tokens = re.sub(r"[^\w]+", " ", lowered, flags=re.UNICODE).replace("_", " ")
    return re.sub(r"\s+", " ", tokens).strip()


def _extract_canonical_author_path(raw_url: str, base_url: str = "") -> tuple[str, str] | None:
    try:
        resolved = urljoin(base_url, raw_url) if base_url else raw_url
        parsed = urlsplit(resolved)
        clean_path = parsed.path.rstrip("/").lower()
        if _STATIC_ASSET_EXT_RE.search(clean_path):
            return None
        match = _AUTHOR_PROFILE_PATH_RE.search(clean_path)
        if not match:
            return None
        slug = _fold_person_name(unquote(match.group(1))).replace(" ", "-")
        if len(slug) < 2:
            return None
        return clean_path, slug
    except ValueError:
        return None


def is_likely_logo_or_icon_image_url(url: str) -> bool:
    clean = (url or "").strip()
    if not clean or clean.startswith(("data:", "javascript:", "vbscript:", "blob:")):
        return True
    parsed = urlsplit(clean)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return True
    if _TRACKING_OR_DECORATIVE_IMG_RE.search(clean) or _FAVICON_OR_TINY_ICON_RE.search(clean):
        return True
    if _GENERIC_LOGO_OR_FALLBACK_RE.search(parsed.path or ""):
        return True
    return False


def _resolve_safe_public_image_url(raw: str, base_url: str) -> str:
    cleaned = html_lib.unescape((raw or "").strip())
    if not cleaned or re.match(r"^(?:data|javascript|vbscript|blob):", cleaned, re.IGNORECASE):
        return ""
    resolved = urljoin(base_url, cleaned)
    try:
        assert_safe_public_url(resolved)
    except (UnsafeURLError, ValueError):
        return ""
    return resolved


def _is_likely_component_tag(value: str, obj: dict[str, Any]) -> bool:
    trimmed = value.strip()
    if not trimmed:
        return False
    looks_like_wrapper = (
        isinstance(obj.get("config"), dict)
        or isinstance(obj.get("props"), dict)
        or isinstance(obj.get("children"), list)
        or isinstance(obj.get("componentGroups"), dict)
    )
    if not looks_like_wrapper:
        return False
    if trimmed.lower() in _COMPONENT_TAG_NAMES:
        return True
    return bool(re.match(r"^[a-z][a-z0-9]*(?:-[a-z0-9]+)+$", trimmed))


def _is_dated_or_html_article_url(raw: str, base_url: str = "") -> bool:
    try:
        resolved = urljoin(base_url, raw) if base_url else raw
        parsed = urlsplit(resolved)
        pathname = parsed.path or ""
        if _extract_canonical_author_path(raw, base_url):
            return False
        if re.search(r"\.html?$", pathname, re.IGNORECASE):
            return True
        if (
            re.search(r"/(?:19|20)\d{2}/\d{2}/", pathname)
            and not _RASTER_IMAGE_PATH_EXT_RE.search(pathname)
            and not _DATED_MEDIA_PATH_PREFIX_RE.search(pathname)
        ):
            return True
        return False
    except ValueError:
        return False


def _is_article_or_post_container(obj: dict[str, Any], base_url: str = "") -> bool:
    for key, val in obj.items():
        if key.lower() in _ARTICLE_CONTAINER_KEYS and val not in (None, "", False):
            return True
    if isinstance(obj.get("hed"), str) and obj["hed"].strip() and isinstance(obj.get("dek"), str) and obj["dek"].strip():
        return True
    for url_key in ("url", "canonicalUrl", "canonical_url", "permalink", "path"):
        raw_url = obj.get(url_key)
        if isinstance(raw_url, str) and raw_url.strip() and _is_dated_or_html_article_url(raw_url, base_url):
            return True
    for type_key in ("__typename", "type", "contentType", "content_type", "kind"):
        raw_type = obj.get(type_key)
        if isinstance(raw_type, str) and raw_type.strip():
            is_author = bool(re.search(r"(?:author|person|contributor|profile|writer|staff|journalist|reporter|columnist|bio)", raw_type, re.IGNORECASE))
            is_article = bool(re.search(r"(?:article|story|post|newsletter|episode|video|podcast|issue|promo|advert|banner|feeditem|card)", raw_type, re.IGNORECASE))
            if is_article and not is_author:
                return True
    raw_name = obj.get("name")
    if isinstance(raw_name, str) and _is_likely_component_tag(raw_name, obj):
        tag = raw_name.lower()
        is_author = bool(re.search(r"(?:author|profile|contributor|bio|writer)", tag))
        is_non_author = bool(re.search(r"(?:story|article|post|card|newsletter|promo|banner|nav|footer|site-header)", tag))
        if is_non_author and not is_author:
            return True
    return False


def _has_strong_author_type_or_key(obj: dict[str, Any], container_key: str | None) -> bool:
    if container_key and container_key.lower() in _EXPLICIT_AUTHOR_CONTAINER_KEYS:
        return True
    for type_key in ("__typename", "type", "contentType", "content_type", "kind"):
        raw_type = obj.get(type_key)
        if isinstance(raw_type, str) and re.search(
            r"(?:author|person|contributor|profile|writer|staff|journalist|reporter|columnist|bio)",
            raw_type,
            re.IGNORECASE,
        ):
            return True
    raw_name = obj.get("name")
    if (
        isinstance(raw_name, str)
        and _is_likely_component_tag(raw_name, obj)
        and re.search(r"(?:author|profile|contributor|bio|writer|byline|staff|person)", raw_name, re.IGNORECASE)
    ):
        return True
    return False


def _has_explicit_author_marker(obj: dict[str, Any], container_key: str | None) -> bool:
    if _has_strong_author_type_or_key(obj, container_key):
        return True
    for key, val in obj.items():
        if key.lower() in _AUTHOR_ONLY_ENTITY_FIELDS and val not in (None, "", False):
            return True
    return False


def _is_generic_page_or_article_container(
    obj: dict[str, Any], container_key: str | None, base_url: str
) -> bool:
    if _is_article_or_post_container(obj, base_url):
        return True
    if container_key and container_key.lower() in _GENERIC_NON_AUTHOR_CONTAINER_KEYS:
        return True
    for key, val in obj.items():
        if key.lower() in _PAGE_OR_COLLECTION_WRAPPER_KEYS and val not in (None, "", False):
            return True
    if isinstance(obj.get("title"), str) and obj["title"].strip() and not _has_explicit_author_marker(obj, container_key):
        return True
    return False


def _is_media_asset_object(obj: dict[str, Any], base_url: str) -> bool:
    for type_key in ("__typename", "type", "contentType", "content_type", "kind"):
        raw_type = obj.get(type_key)
        if isinstance(raw_type, str) and re.match(
            r"^(?:image|imageobject|photo|media|mediaobject|asset|picture|file|crop|rendition|thumbnail)$",
            raw_type.strip(),
            re.IGNORECASE,
        ):
            return True
    keys_lower = [k.lower() for k in obj.keys()]
    if any(k in _PERSON_STRONG_CONTEXT_KEYS for k in keys_lower):
        return False
    if any(k in {"src", "srcset", "width", "height", "aspectratio", "aspect_ratio", "mimetype"} for k in keys_lower):
        return True
    for url_key in ("url", "href", "path", "uri", "canonicalUrl", "canonical_url"):
        val = obj.get(url_key)
        if isinstance(val, str) and val.strip():
            if _extract_canonical_author_path(val, base_url):
                return False
            try:
                resolved = urljoin(base_url, val) if base_url else val
                if _STATIC_ASSET_EXT_RE.search(urlsplit(resolved).path or ""):
                    return True
            except ValueError:
                pass
    return False


def _node_conflicts_with_target(
    obj: dict[str, Any],
    target_name: str,
    target_slug: str,
    base_url: str,
    page_author_path: tuple[str, str] | None = None,
) -> bool:
    node_matches_target_name = False
    for key, val in obj.items():
        if key.lower() in _STRICT_PERSON_NAME_KEYS and isinstance(val, str) and val.strip():
            folded = _fold_person_name(val)
            if folded and target_name:
                if folded != target_name:
                    return True
                node_matches_target_name = True
    raw_name = obj.get("name")
    if isinstance(raw_name, str) and raw_name.strip() and not _is_likely_component_tag(raw_name, obj):
        folded = _fold_person_name(raw_name)
        if folded and target_name:
            if folded == target_name:
                node_matches_target_name = True
            elif not _is_media_asset_object(obj, base_url):
                keys_lower = [k.lower() for k in obj.keys()]
                has_strong_ctx = any(k in _PERSON_STRONG_CONTEXT_KEYS for k in keys_lower)
                has_url_ctx = any(k in _AUTHOR_URL_CONFLICT_KEYS for k in keys_lower)
                has_author_type = _has_strong_author_type_or_key(obj, None)
                if has_strong_ctx or has_url_ctx or has_author_type:
                    words = [w for w in folded.split(" ") if w]
                    has_non_latin = any(ord(ch) > 0x7F for ch in folded)
                    is_non_latin_name = has_non_latin and 2 <= len(folded) <= 40 and len(words) <= 4
                    is_multi_word_latin = 2 <= len(words) <= 4
                    is_single_word_person = (
                        len(words) == 1
                        and len(folded) >= 2
                        and folded not in _GENERIC_SINGLE_WORD_LABELS
                        and (has_author_type or any(k in _AUTHOR_ONLY_ENTITY_FIELDS for k in keys_lower))
                    )
                    if is_non_latin_name or is_multi_word_latin or is_single_word_person:
                        return True
    for key, val in obj.items():
        if key.lower() not in _AUTHOR_URL_CONFLICT_KEYS:
            continue
        if isinstance(val, str) and val.strip():
            parsed = _extract_canonical_author_path(val, base_url)
            if parsed and target_slug and parsed[1] != target_slug:
                if page_author_path and parsed[0] == page_author_path[0] and (node_matches_target_name or not target_name):
                    continue
                return True
    return False


def _slice_balanced_json(source: str, start_idx: int, max_chars: int, max_depth: int) -> str | None:
    if start_idx >= len(source) or source[start_idx] not in "{[":
        return None
    end_limit = min(len(source), start_idx + max_chars)
    depth = 0
    in_string = False
    escaped = False
    for i in range(start_idx, end_limit):
        ch = source[i]
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
        elif ch in "{[":
            depth += 1
            if depth > max_depth + 8:
                return None
        elif ch in "}]":
            depth -= 1
            if depth == 0:
                return source[start_idx : i + 1]
            if depth < 0:
                return None
    return None


def _decode_js_string_literal_body(inner: str) -> str:
    """Single-pass JS string escape decoder without eval."""
    out: list[str] = []
    idx = 0
    length = len(inner)
    simple_escapes = {
        "\\": "\\",
        "'": "'",
        '"': '"',
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "b": "\b",
        "f": "\f",
        "v": "\v",
        "0": "\0",
    }
    while idx < length:
        ch = inner[idx]
        if ch != "\\" or idx + 1 >= length:
            out.append(ch)
            idx += 1
            continue
        idx += 1
        esc = inner[idx]
        if esc in simple_escapes:
            out.append(simple_escapes[esc])
            idx += 1
        elif esc == "x":
            hex2 = inner[idx + 1 : idx + 3]
            if len(hex2) == 2 and all(c in "0123456789abcdefABCDEF" for c in hex2):
                out.append(chr(int(hex2, 16)))
                idx += 3
            else:
                out.append("x")
                idx += 1
        elif esc == "u":
            if idx + 1 < length and inner[idx + 1] == "{":
                close_brace = inner.find("}", idx + 2)
                if close_brace != -1 and close_brace - (idx + 2) <= 6:
                    hex_u = inner[idx + 2 : close_brace]
                    if hex_u and all(c in "0123456789abcdefABCDEF" for c in hex_u):
                        cp = int(hex_u, 16)
                        if cp <= 0x10FFFF:
                            out.append(chr(cp))
                            idx = close_brace + 1
                            continue
            hex4 = inner[idx + 1 : idx + 5]
            if len(hex4) == 4 and all(c in "0123456789abcdefABCDEF" for c in hex4):
                out.append(chr(int(hex4, 16)))
                idx += 5
            else:
                out.append("u")
                idx += 1
        elif esc == "\n":
            idx += 1
        elif esc == "\r":
            idx += 2 if (idx + 1 < length and inner[idx + 1] == "\n") else 1
        else:
            out.append(esc)
            idx += 1
    return "".join(out)


def _extract_json_parse_string_arg(source: str, start_idx: int, max_chars: int) -> str | None:
    if start_idx >= len(source) or source[start_idx] not in {'"', "'"}:
        return None
    quote = source[start_idx]
    end_limit = min(len(source), start_idx + max_chars)
    escaped = False
    for i in range(start_idx + 1, end_limit):
        ch = source[i]
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == quote:
            raw_literal = source[start_idx : i + 1]
            if quote == '"':
                try:
                    decoded = json.loads(raw_literal)
                    if isinstance(decoded, str):
                        return decoded
                except ValueError:
                    pass
            return _decode_js_string_literal_body(source[start_idx + 1 : i])
    return None


def _parse_json_with_depth_cap(raw_json: str) -> Any | None:
    if not raw_json or len(raw_json) > MAX_HYDRATION_SCRIPT_CHARS:
        return None
    depth = 0
    in_string = False
    escaped = False
    for ch in raw_json:
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
        elif ch in "{[":
            depth += 1
            if depth > MAX_HYDRATION_JSON_DEPTH + 12:
                return None
        elif ch in "}]":
            depth -= 1
            if depth < 0:
                return None
    if depth != 0:
        return None
    try:
        return json.loads(raw_json)
    except ValueError:
        return None


def _extract_hydration_json_payloads(html: str) -> list[Any]:
    payloads: list[Any] = []
    lower_html = html.lower()
    cursor = 0
    total_chars = 0
    while (
        cursor < len(html)
        and len(payloads) < MAX_HYDRATION_SCRIPTS_SCANNED
        and total_chars < MAX_TOTAL_HYDRATION_CHARS
    ):
        open_start = lower_html.find("<script", cursor)
        if open_start == -1:
            break
        open_end = html.find(">", open_start + 7)
        if open_end == -1:
            break
        close_start = lower_html.find("</script", open_end + 1)
        if close_start == -1:
            break
        close_end = html.find(">", close_start + 8)
        cursor = close_start + 9 if close_end == -1 else close_end + 1

        attr_text = html[open_start + 7 : open_end]
        if re.search(r"\bsrc\s*=", attr_text, re.IGNORECASE):
            continue
        if re.search(r"\btype\s*=\s*[\"']?\s*application/ld\+json", attr_text, re.IGNORECASE):
            continue
        raw_body = html[open_end + 1 : close_start].strip()
        if not raw_body or len(raw_body) > MAX_HYDRATION_SCRIPT_CHARS:
            continue
        if total_chars + len(raw_body) > MAX_TOTAL_HYDRATION_CHARS:
            continue

        is_json_script = bool(
            re.search(r"\bid\s*=\s*[\"'](?:__NEXT_DATA__|__NUXT_DATA__)[\"']", attr_text, re.IGNORECASE)
            or re.search(r"\btype\s*=\s*[\"']?\s*application/(?:[a-z0-9.+-]+\+)?json", attr_text, re.IGNORECASE)
        )
        if is_json_script:
            total_chars += len(raw_body)
            parsed = _parse_json_with_depth_cap(raw_body)
            if isinstance(parsed, (dict, list)):
                payloads.append(parsed)
            continue

        if "__" not in raw_body:
            continue
        for match in _HYDRATION_ASSIGNMENT_RE.finditer(raw_body):
            if len(payloads) >= MAX_HYDRATION_SCRIPTS_SCANNED:
                break
            rhs_idx = match.end()
            while rhs_idx < len(raw_body) and raw_body[rhs_idx].isspace():
                rhs_idx += 1
            if rhs_idx >= len(raw_body):
                continue
            json_candidate: str | None = None
            if raw_body.startswith("JSON.parse(", rhs_idx):
                arg_idx = rhs_idx + len("JSON.parse(")
                while arg_idx < len(raw_body) and raw_body[arg_idx].isspace():
                    arg_idx += 1
                json_candidate = _extract_json_parse_string_arg(
                    raw_body, arg_idx, MAX_HYDRATION_SCRIPT_CHARS
                )
            elif raw_body[rhs_idx] in "{[":
                json_candidate = _slice_balanced_json(
                    raw_body,
                    rhs_idx,
                    MAX_HYDRATION_SCRIPT_CHARS,
                    MAX_HYDRATION_JSON_DEPTH,
                )
            if json_candidate:
                total_chars += len(json_candidate)
                parsed = _parse_json_with_depth_cap(json_candidate)
                if isinstance(parsed, (dict, list)):
                    payloads.append(parsed)
    return payloads


def _parse_aspect_ratio(raw: Any) -> float | None:
    if isinstance(raw, (int, float)) and raw > 0:
        return float(raw)
    if isinstance(raw, str):
        m = re.match(r"^\s*(\d+(?:\.\d+)?)\s*[:/]\s*(\d+(?:\.\d+)?)\s*$", raw)
        if m:
            a, b = float(m.group(1)), float(m.group(2))
            if a > 0 and b > 0:
                return a / b
    return None


def _extract_rich_text_bio(value: Any, depth: int = 0) -> str:
    if depth > 5 or value is None:
        return ""
    if isinstance(value, str):
        cleaned = _strip_tags(value)
        return cleaned if len(cleaned) >= 4 else ""
    if isinstance(value, list):
        parts = [_extract_rich_text_bio(item, depth + 1) for item in value[:12]]
        joined = " ".join(p for p in parts if p).strip()
        return joined if len(joined) >= 4 else ""
    if isinstance(value, dict):
        for key in ("plaintext", "plainText", "extended", "default", "text", "html", "content", "value", "markdown"):
            v = value.get(key)
            if isinstance(v, str) and v.strip():
                cleaned = _strip_tags(v)
                if len(cleaned) >= 4:
                    return cleaned
        if isinstance(value.get("children"), list):
            return _extract_rich_text_bio(value["children"], depth + 1)
    return ""


def _sanitize_bio_candidate(raw: str, target_norm_name: str) -> str:
    cleaned = _strip_tags(raw)
    if len(cleaned) < 15 or re.match(r"^https?://", cleaned, re.IGNORECASE):
        return ""
    if cleaned.startswith(("{", "[")) or _BOILERPLATE_BIO_RE.search(cleaned):
        return ""
    folded = _fold_person_name(cleaned)
    if not folded or (target_norm_name and folded == target_norm_name):
        return ""
    return f"{cleaned[:497].rstrip()}..." if len(cleaned) > 500 else cleaned


def _normalize_social_url(field_key: str, raw_value: str) -> str:
    val = (raw_value or "").strip()
    if not val or re.match(r"^(?:mailto|tel):", val, re.IGNORECASE):
        return ""
    low_key = field_key.lower()
    if re.match(r"^https?://", val, re.IGNORECASE):
        try:
            assert_safe_public_url(val)
        except (UnsafeURLError, ValueError):
            return ""
        parsed = urlsplit(val)
        host = (parsed.hostname or "").lower().removeprefix("www.").removeprefix("mobile.")
        segments = [s for s in parsed.path.split("/") if s]
        if host in {"twitter.com", "x.com"} and len(segments) == 1:
            handle = segments[0].lstrip("@")
            if re.match(r"^[A-Za-z0-9_]{1,15}$", handle) and handle.lower() not in _RESERVED_TWITTER_HANDLES:
                return f"https://x.com/{handle}"
            return ""
        if host == "bsky.app" and len(segments) == 2 and segments[0] == "profile" and re.match(r"^[A-Za-z0-9._:-]+$", segments[1]):
            return f"https://bsky.app/profile/{segments[1].lower()}"
        if host == "github.com" and len(segments) == 1:
            user = segments[0]
            if user.lower() not in _RESERVED_GITHUB_PATHS and re.match(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$", user):
                return f"https://github.com/{user}"
            return ""
        if host not in _EXCLUDED_MASTODON_HOSTS and len(segments) == 1 and re.match(r"^@[A-Za-z0-9_.-]{1,64}$", segments[0]):
            return f"{parsed.scheme.lower()}://{parsed.netloc.lower()}/{segments[0]}"
        return ""

    clean_handle = val.lstrip("@").strip()
    if low_key in {"twitter", "x", "twitterhandle", "twitter_handle"}:
        if re.match(r"^[A-Za-z0-9_]{1,15}$", clean_handle) and clean_handle.lower() not in _RESERVED_TWITTER_HANDLES:
            return f"https://x.com/{clean_handle}"
    elif low_key in {"bluesky", "bsky", "blueskyhandle", "bluesky_handle"}:
        if re.match(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$", clean_handle, re.IGNORECASE):
            return f"https://bsky.app/profile/{clean_handle.lower()}"
    elif low_key in {"github", "githubusername", "github_username"}:
        if clean_handle.lower() not in _RESERVED_GITHUB_PATHS and re.match(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$", clean_handle):
            return f"https://github.com/{clean_handle}"
    elif low_key == "mastodon" and "@" in clean_handle:
        parts = [p for p in clean_handle.split("@") if p]
        if len(parts) == 2:
            return _normalize_social_url("mastodon", f"https://{parts[1]}/@{parts[0]}")
    return ""


def _extract_dimensions_from_obj_or_url(ctx_obj: dict[str, Any], url: str) -> tuple[int, int] | None:
    try:
        w = int(ctx_obj.get("width") or 0)
    except (TypeError, ValueError):
        w = 0
    try:
        h = int(ctx_obj.get("height") or 0)
    except (TypeError, ValueError):
        h = 0
    if w > 0 and h > 0:
        return w, h
    sources = ctx_obj.get("sources")
    if isinstance(sources, list):
        for entry in sources:
            if not isinstance(entry, dict):
                continue
            transforms = entry.get("transforms")
            fit = transforms.get("fit") if isinstance(transforms, dict) else None
            if isinstance(fit, list) and len(fit) == 2:
                try:
                    fw, fh = int(fit[0]), int(fit[1])
                    if fw > 0 and fh > 0:
                        return fw, fh
                except (TypeError, ValueError):
                    pass
    url_dim = re.search(r"[-_](\d{2,4})x(\d{2,4})(?:\.[a-z0-9]+)?(?:[?#].*)?$", url, re.IGNORECASE)
    if url_dim:
        uw, uh = int(url_dim.group(1)), int(url_dim.group(2))
        if uw > 0 and uh > 0:
            return uw, uh
    return None


def extract_author_hydration_signals_from_html(
    html: str,
    page_url: str,
    *,
    author_name_hint: str = "",
    excluded_urls: tuple[str, ...] | list[str] = (),
) -> dict[str, Any]:
    """Extract author portrait URL, bio, and author-scoped social links from SPA hydration JSON."""
    empty: dict[str, Any] = {"avatar_url": "", "bio": "", "same_as": []}
    if not html or not page_url:
        return empty

    target_norm_name = _fold_person_name(author_name_hint)
    target_slug = target_norm_name.replace(" ", "-")[:120] if target_norm_name else ""
    target_tokens = [t for t in target_norm_name.split(" ") if len(t) >= 3]
    page_author_path = _extract_canonical_author_path(page_url)
    effective_slug = target_slug or (page_author_path[1] if page_author_path else "")
    if not target_norm_name and not page_author_path:
        return empty

    excluded_set = {u.strip().lower() for u in excluded_urls if isinstance(u, str) and u.strip()}
    payloads = _extract_hydration_json_payloads(html)
    if not payloads:
        return empty

    matched_scopes: list[tuple[dict[str, Any], int, bool]] = []
    seen_scope_ids: set[int] = set()
    total_nodes = 0
    nested_parses = 0
    token_hints = [
        t
        for t in (
            ([target_tokens[-1]] if target_tokens else [])
            + ([target_norm_name] if any(ord(ch) > 0x7F for ch in target_norm_name) and len(target_norm_name) >= 2 else [])
            + ([effective_slug] if effective_slug else [])
        )
        if len(t) >= 2
    ]

    def score_match(obj: dict[str, Any], key_in_parent: str | None) -> tuple[int, bool]:
        if _is_article_or_post_container(obj, page_url) or _node_conflicts_with_target(
            obj, target_norm_name, effective_slug, page_url, page_author_path
        ):
            return 0, False
        score = 0
        matched_author_url = False
        matched_non_byline = False
        matched_byline = False
        for key in _PERSON_NAME_KEYS:
            val = obj.get(key)
            if not isinstance(val, str) or not val.strip():
                continue
            if key == "name" and _is_likely_component_tag(val, obj):
                continue
            if target_norm_name and _fold_person_name(val) == target_norm_name:
                if key.lower() in _BYLINE_ONLY_NAME_KEYS:
                    matched_byline = True
                else:
                    matched_non_byline = True
                if score == 0:
                    score += 100
        for key in _AUTHOR_URL_KEYS:
            if key == "slug":
                continue
            val = obj.get(key)
            if not isinstance(val, str) or not val.strip():
                continue
            parsed_path = _extract_canonical_author_path(val, page_url)
            if parsed_path:
                if page_author_path and (parsed_path[0] == page_author_path[0] or parsed_path[1] == page_author_path[1]):
                    score += 85
                    matched_author_url = True
                    break
                if effective_slug and parsed_path[1] == effective_slug:
                    score += 80
                    matched_author_url = True
                    break
        if score == 0 and effective_slug and isinstance(obj.get("slug"), str):
            obj_slug = _fold_person_name(obj["slug"]).replace(" ", "-")
            has_shape = any(k in obj for k in ("avatar", "headshot", "profileImage", "bio", "longBio", "dangerousBio")) or (
                isinstance(obj.get("__typename"), str)
                and bool(re.search(r"author|person|contributor|profile", obj["__typename"], re.IGNORECASE))
            )
            if obj_slug == effective_slug and has_shape:
                score += 80
        if score == 0:
            return 0, False
        if (
            matched_byline
            and not matched_non_byline
            and not matched_author_url
            and not _has_explicit_author_marker(obj, key_in_parent)
            and ("title" in obj or "lede" in obj)
        ):
            return 0, False
        for tk in ("__typename", "type", "contentType"):
            val = obj.get(tk)
            if isinstance(val, str) and re.search(r"(?:author|person|contributor|profile|staff|writer)", val, re.IGNORECASE):
                score += 20
                break
        return score, matched_author_url

    def resolve_scope(
        matched: dict[str, Any],
        parent: dict[str, Any] | None,
        key_in_parent: str | None,
        parent_key: str | None,
    ) -> tuple[dict[str, Any], str | None]:
        if not parent or not key_in_parent:
            return matched, key_in_parent
        if _is_generic_page_or_article_container(parent, parent_key, page_url) or _node_conflicts_with_target(
            parent, target_norm_name, effective_slug, page_url, page_author_path
        ):
            return matched, key_in_parent
        low = key_in_parent.lower()
        if low in {"config", "props", "attributes"}:
            p_name = parent.get("name")
            is_author_comp = (
                isinstance(p_name, str)
                and _is_likely_component_tag(p_name, parent)
                and bool(re.search(r"(?:author|profile|contributor|bio|writer|byline|staff|person)", p_name, re.IGNORECASE))
                and (isinstance(parent.get("children"), list) or _has_explicit_author_marker(parent, parent_key))
            )
            has_author_wrapper = _has_explicit_author_marker(parent, parent_key) and (
                isinstance(parent.get("children"), list)
                or any(k in parent for k in ("image", "avatar", "headshot", "lede", "bio"))
            )
            if is_author_comp or has_author_wrapper:
                return parent, parent_key
            return matched, key_in_parent
        if low in {"header", "profile", "meta", "info", "details", "data"}:
            if len(parent) <= 15 and _has_explicit_author_marker(parent, parent_key):
                if low in {"meta", "info", "details", "data"} and not _has_strong_author_type_or_key(parent, parent_key):
                    return matched, key_in_parent
                return parent, parent_key
        return matched, key_in_parent

    def search(
        node: Any,
        parent: dict[str, Any] | None,
        key_in_parent: str | None,
        parent_key: str | None,
        depth: int,
        allow_nested: bool,
    ) -> None:
        nonlocal total_nodes, nested_parses
        if depth > MAX_HYDRATION_JSON_DEPTH or total_nodes >= MAX_HYDRATION_NODES_VISITED or node is None:
            return
        if isinstance(node, str):
            if allow_nested and nested_parses < _MAX_NESTED_JSON_PARSE_CALLS and 20 <= len(node) <= _MAX_NESTED_JSON_STRING_CHARS:
                stripped = node.strip()
                if stripped.startswith(("{", "[")):
                    lowered = stripped.lower()
                    if not token_hints or any(tok in lowered for tok in token_hints):
                        nested_parses += 1
                        nested_obj = _parse_json_with_depth_cap(stripped)
                        if isinstance(nested_obj, (dict, list)):
                            search(nested_obj, None, None, None, depth + 1, False)
            return
        if not isinstance(node, (dict, list)):
            return
        total_nodes += 1
        if isinstance(node, list):
            for item in node:
                if total_nodes >= MAX_HYDRATION_NODES_VISITED:
                    break
                search(item, None, None, None, depth + 1, allow_nested)
            return
        match_score, matched_author_url = score_match(node, key_in_parent)
        if match_score >= 80:
            scope_root, root_key = resolve_scope(node, parent, key_in_parent, parent_key)
            if id(scope_root) not in seen_scope_ids:
                seen_scope_ids.add(id(scope_root))
                is_explicit_author_scope = (
                    matched_author_url
                    or _has_explicit_author_marker(scope_root, root_key)
                    or _has_explicit_author_marker(node, key_in_parent)
                    or bool(page_author_path and not _is_article_or_post_container(scope_root, page_url))
                )
                matched_scopes.append((scope_root, match_score, is_explicit_author_scope))
        for k, v in node.items():
            if total_nodes >= MAX_HYDRATION_NODES_VISITED:
                break
            search(v, node, k, key_in_parent, depth + 1, allow_nested)

    for payload in payloads:
        if total_nodes >= MAX_HYDRATION_NODES_VISITED:
            break
        search(payload, None, None, None, 0, True)

    if not matched_scopes:
        return empty

    best_avatar: tuple[str, int] | None = None
    best_bio: tuple[str, int] | None = None
    same_as: list[str] = []
    seen_same_as: set[str] = set()

    def consider_avatar(raw_url: str, key_path: str, ctx_obj: dict[str, Any], m_score: int, explicit_w: int = 0) -> None:
        nonlocal best_avatar
        safe_url = _resolve_safe_public_image_url(raw_url, page_url)
        if not safe_url or safe_url.lower() in excluded_set or is_likely_logo_or_icon_image_url(safe_url):
            return
        # Reject obvious HTML/article page links masquerading in generic `url` fields
        if _is_dated_or_html_article_url(safe_url, page_url):
            return
        alt_raw = str(ctx_obj.get("alt") or ctx_obj.get("altText") or ctx_obj.get("alt_text") or "").strip().lower()
        if alt_raw and _NON_PORTRAIT_ALT_RE.search(alt_raw):
            return
        aspect = _parse_aspect_ratio(ctx_obj.get("aspectRatio") or ctx_obj.get("aspect_ratio"))
        if aspect is not None and (aspect > 1.75 or aspect < 0.45):
            return
        try:
            declared_w = int(ctx_obj.get("width") or 0)
        except (TypeError, ValueError):
            declared_w = 0
        dims = _extract_dimensions_from_obj_or_url(ctx_obj, safe_url)
        if dims is None and declared_w > 0 and aspect is not None:
            dims = (declared_w, max(1, round(declared_w / aspect)))
        w, h = dims if dims is not None else (0, 0)
        if w > 0 and h > 0:
            if w <= 32 or h <= 32:
                return
            ratio = w / h
            if ratio > 1.75 or ratio < 0.45:
                return
        score = 50 + min(25, (m_score - 80) // 2)
        if _DEDICATED_PORTRAIT_KEY_RE.search(key_path):
            score += 35
        img_size = str(ctx_obj.get("imageSize") or "").lower()
        if img_size in {"square", "portrait"} or (aspect is not None and 0.65 <= aspect <= 1.45) or (w >= 80 and h >= 80 and 0.65 <= w / h <= 1.45):
            score += 20
        if alt_raw and (
            (target_norm_name and target_norm_name in _fold_person_name(alt_raw))
            or any(tok in _fold_person_name(alt_raw) for tok in target_tokens)
            or re.search(r"\b(?:portrait|headshot|head\s+shot|avatar|photo)\b", alt_raw)
        ):
            score += 20
        url_lower = safe_url.lower()
        basename_lower = url_lower.split("?")[0].rsplit("/", 1)[-1]
        if re.search(r"(?:book[-_]?cover|banner|illustration|diagram|screenshot|infographic|hero)", basename_lower):
            score -= 40
        if target_tokens and any(tok in url_lower for tok in target_tokens):
            score += 15
        if not key_path.lower().endswith(".srcset") and key_path.lower() != "srcset":
            score += 5
        eff_w = explicit_w or w or declared_w
        if 180 <= eff_w <= 1200:
            score += 8 + min(6, eff_w // 200)
        elif 0 < eff_w < 80:
            score -= 10
        if score >= 55 and (best_avatar is None or score > best_avatar[1]):
            best_avatar = (safe_url, score)

    def consider_bio(raw: str, priority: int) -> None:
        nonlocal best_bio
        cleaned = _sanitize_bio_candidate(raw, target_norm_name)
        if not cleaned:
            return
        score = priority + (20 if len(cleaned) >= 60 else 10 if len(cleaned) >= 30 else 0)
        if best_bio is None or score > best_bio[1]:
            best_bio = (cleaned, score)

    def inspect_scoped(
        node: Any,
        key_path: str,
        current_key: str | None,
        depth: int,
        m_score: int,
        visited: list[int],
        in_img: bool,
        in_bio: bool,
        is_explicit_author_scope: bool,
    ) -> None:
        if depth > _MAX_SCOPED_DEPTH or visited[0] >= _MAX_SCOPED_NODES or not isinstance(node, (dict, list)):
            return
        visited[0] += 1
        if isinstance(node, list):
            for item in node[:40]:
                if visited[0] >= _MAX_SCOPED_NODES:
                    break
                inspect_scoped(item, key_path, current_key, depth + 1, m_score, visited, in_img, in_bio, is_explicit_author_scope)
            return
        if depth > 0:
            if _is_generic_page_or_article_container(node, current_key, page_url) or _node_conflicts_with_target(
                node, target_norm_name, effective_slug, page_url, page_author_path
            ):
                return
            for sub_key in ("config", "props", "attributes", "header", "meta"):
                sub = node.get(sub_key)
                if isinstance(sub, dict) and (
                    _is_article_or_post_container(sub, page_url)
                    or _node_conflicts_with_target(sub, target_norm_name, effective_slug, page_url, page_author_path)
                ):
                    return
        raw_tag = node.get("name")
        tag = raw_tag.lower() if isinstance(raw_tag, str) and _is_likely_component_tag(raw_tag, node) else ""
        local_img = in_img or tag in {"image", "img", "avatar", "portrait"}
        local_bio = in_bio or tag in {"html", "bio", "rich-text", "author-bio"}
        in_direct_author_scope = depth == 0 or (
            current_key is not None and current_key.lower() in _DIRECT_AUTHOR_SUBCONTAINER_KEYS
        )

        if isinstance(node.get("network"), str) and isinstance(node.get("handle"), str):
            social = _normalize_social_url(node["network"], node["handle"])
            if social and social not in seen_same_as:
                seen_same_as.add(social)
                same_as.append(social)

        for k, v in node.items():
            if visited[0] >= _MAX_SCOPED_NODES:
                break
            low = k.lower()
            if _is_non_author_subtree_key(k) or low in _NON_PORTRAIT_IMAGE_KEYS:
                continue
            if low == "lede" and (not is_explicit_author_scope or not in_direct_author_scope):
                continue
            next_path = f"{key_path}.{k}" if key_path else k
            if low in {"sameas", "same_as"}:
                entries = v if isinstance(v, list) else ([v] if isinstance(v, str) else [])
                for entry in entries:
                    if isinstance(entry, str):
                        social = _normalize_social_url("sameAs", entry)
                        if social and social not in seen_same_as:
                            seen_same_as.add(social)
                            same_as.append(social)
                continue
            if isinstance(v, str) and v.strip() and low in {
                "twitter", "x", "twitterhandle", "twitter_handle",
                "bluesky", "bsky", "blueskyhandle", "bluesky_handle",
                "mastodon", "github", "githubusername", "github_username",
            }:
                social = _normalize_social_url(low, v)
                if social and social not in seen_same_as:
                    seen_same_as.add(social)
                    same_as.append(social)
            if low in _BIO_PRIMARY_KEYS:
                consider_bio(_extract_rich_text_bio(v), 100)
                continue
            if low in _BIO_SECONDARY_KEYS:
                if low in {"content", "html", "body"}:
                    if local_bio or "bio" in key_path.lower() or "html" in key_path.lower():
                        consider_bio(_extract_rich_text_bio(v), 95)
                else:
                    consider_bio(_extract_rich_text_bio(v), 80)
                continue
            if low in _BIO_ROLE_KEYS and isinstance(v, str):
                if low != "title" or (
                    is_explicit_author_scope and in_direct_author_scope and len(v.strip()) <= 80 and "?" not in v
                ):
                    consider_bio(v, 40)
                continue
            if isinstance(v, str) and v.strip():
                if low == "srcset" and local_img:
                    has_canonical_src = any(
                        isinstance(node.get(ck), str)
                        and bool(node[ck].strip())
                        and not str(node[ck]).strip().lower().startswith("data:")
                        for ck in ("src", "url")
                    )
                    if has_canonical_src:
                        continue
                    best_src: tuple[str, int] | None = None
                    for m in _SRCSET_ENTRY_RE.finditer(v):
                        cand = _resolve_safe_public_image_url(m.group(1).rstrip(","), page_url)
                        if not cand:
                            continue
                        width = int(m.group(2)) if m.group(2) else 0
                        if best_src is None or (width > best_src[1] and width <= 1200):
                            best_src = (cand, width)
                    if best_src:
                        consider_avatar(best_src[0], next_path, node, m_score, best_src[1])
                    continue
                if low in _IMAGE_URL_FIELD_KEYS and (local_img or _DEDICATED_PORTRAIT_KEY_RE.search(next_path) or low not in {"url", "src"}):
                    is_img_ext = bool(re.search(r"\.(?:jpg|jpeg|png|webp|avif|gif)(?:[?#].*)?$", v, re.IGNORECASE))
                    is_dedicated = low != "url" or local_img or bool(_DEDICATED_PORTRAIT_KEY_RE.search(key_path))
                    if is_dedicated and (is_img_ext or local_img or _DEDICATED_PORTRAIT_KEY_RE.search(next_path)):
                        if not _extract_canonical_author_path(v, page_url):
                            consider_avatar(v, next_path, node, m_score)
                    continue
            if isinstance(v, (dict, list)):
                child_img = local_img or low in _IMAGE_CONTAINER_KEYS or bool(_DEDICATED_PORTRAIT_KEY_RE.search(low))
                inspect_scoped(v, next_path, k, depth + 1, m_score, visited, child_img, local_bio, is_explicit_author_scope)

    for scope_root, m_score, is_explicit_author_scope in matched_scopes:
        inspect_scoped(scope_root, "", None, 0, m_score, [0], False, False, is_explicit_author_scope)

    return {
        "avatar_url": best_avatar[0] if best_avatar else "",
        "bio": best_bio[0] if best_bio else "",
        "same_as": same_as,
    }
