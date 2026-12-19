/**
 * ReaderPod RSSHub Route Grammar, Normalizer & Upstream Origin Map
 *
 * Single Source of Truth (SSOT) in Cloudflare Workers for validating and normalizing
 * `rsshub://<namespace>/<path>` URLs without leaking internal container pseudo-URLs
 * (`http://rsshub.internal`) or allowing admin/SSRF path traversal (`/api/*`, `/__internal/*`, `..`).
 */

import { isSafePublicHttpUrl } from "./feed-parser";
export { sha256Hex } from "./r2-cache";

export const READERPOD_FEED_UA = "ReaderPod/1.0 (+https://getreaderpod.app)";
export const RSSHUB_RAW_R2_CACHE_PREFIX = "feeds/rsshub-raw/v1/";

const RSSHUB_SCHEME_PREFIX = "rsshub://";
const RSSHUB_GRAMMAR_RE = /^rsshub:\/\/([a-z0-9][a-z0-9_-]{0,48})\/([^\s#<>]{1,512})$/i;
const CONTROL_OR_BACKSLASH_RE = /[\u0000-\u001f\u007f\\]/;

export const BLOCKED_RSSHUB_NAMESPACES = new Set([
  "api",
  "__internal",
  "internal",
  "healthz",
  "metrics",
  "robots.txt",
  "favicon.ico",
]);

/**
 * Sanctioned protocol-adapter map for well-known RSSHub namespaces so `parseCanonicalFeed`
 * always receives a canonical HTTPS upstream `site_url` as `baseUrl` (never `rsshub://` or
 * `http://rsshub.internal`), ensuring relative `<img src>` and `ImageRefererPolicy` work cleanly.
 */
export const RSSHUB_NAMESPACE_ORIGIN_MAP: Record<string, { siteUrl: string; siteDomain: string }> = {
  sspai: { siteUrl: "https://sspai.com/", siteDomain: "sspai.com" },
  github: { siteUrl: "https://github.com/", siteDomain: "github.com" },
  youtube: { siteUrl: "https://www.youtube.com/", siteDomain: "youtube.com" },
  telegram: { siteUrl: "https://t.me/", siteDomain: "t.me" },
  bilibili: { siteUrl: "https://www.bilibili.com/", siteDomain: "bilibili.com" },
  zhihu: { siteUrl: "https://www.zhihu.com/", siteDomain: "zhihu.com" },
  "36kr": { siteUrl: "https://36kr.com/", siteDomain: "36kr.com" },
  v2ex: { siteUrl: "https://www.v2ex.com/", siteDomain: "v2ex.com" },
  ithome: { siteUrl: "https://www.ithome.com/", siteDomain: "ithome.com" },
  juejin: { siteUrl: "https://juejin.cn/", siteDomain: "juejin.cn" },
  nasa: { siteUrl: "https://apod.nasa.gov/", siteDomain: "apod.nasa.gov" },
  reddit: { siteUrl: "https://www.reddit.com/", siteDomain: "reddit.com" },
  twitter: { siteUrl: "https://x.com/", siteDomain: "x.com" },
  medium: { siteUrl: "https://medium.com/", siteDomain: "medium.com" },
  substack: { siteUrl: "https://substack.com/", siteDomain: "substack.com" },
  guokr: { siteUrl: "https://www.guokr.com/", siteDomain: "guokr.com" },
  woshipm: { siteUrl: "https://www.woshipm.com/", siteDomain: "woshipm.com" },
  douban: { siteUrl: "https://www.douban.com/", siteDomain: "douban.com" },
  cls: { siteUrl: "https://www.cls.cn/", siteDomain: "cls.cn" },
  wallstreetcn: { siteUrl: "https://wallstreetcn.com/", siteDomain: "wallstreetcn.com" },
  thepaper: { siteUrl: "https://www.thepaper.cn/", siteDomain: "thepaper.cn" },
  ptt: { siteUrl: "https://www.ptt.cc/", siteDomain: "ptt.cc" },
  note: { siteUrl: "https://note.com/", siteDomain: "note.com" },
  velog: { siteUrl: "https://velog.io/", siteDomain: "velog.io" },
  weibo: { siteUrl: "https://weibo.com/", siteDomain: "weibo.com" },
  xiaohongshu: { siteUrl: "https://www.xiaohongshu.com/", siteDomain: "xiaohongshu.com" },
  arxiv: { siteUrl: "https://arxiv.org/", siteDomain: "arxiv.org" },
  hackernews: { siteUrl: "https://news.ycombinator.com/", siteDomain: "news.ycombinator.com" },
  producthunt: { siteUrl: "https://www.producthunt.com/", siteDomain: "producthunt.com" },
  huggingface: { siteUrl: "https://huggingface.co/", siteDomain: "huggingface.co" },
  mastodon: { siteUrl: "https://mastodon.social/", siteDomain: "mastodon.social" },
  bsky: { siteUrl: "https://bsky.app/", siteDomain: "bsky.app" },
};

export interface ParsedRssHubRoute {
  canonicalUrl: string;
  namespace: string;
  routePath: string;
  upstreamSiteUrl: string | null;
  siteDomain: string | null;
}

export interface ProtocolRssHubRouteMatch {
  feedUrl: string;
  title: string;
  subtitle: string;
  siteUrl: string;
  siteDomain: string;
  sourceKind: "feed" | "writer" | "newsletter" | "podcast" | "video" | "channel";
  transport: "rsshub" | "direct_rss";
}

export function isRssHubUrl(raw: string | null | undefined): boolean {
  if (typeof raw !== "string") return false;
  return raw.trim().toLowerCase().startsWith(RSSHUB_SCHEME_PREFIX);
}

function hasUnsafePathSegments(pathname: string): boolean {
  if (!pathname || pathname.includes("//")) return true;
  const segments = pathname.split("/");
  for (const rawSeg of segments) {
    if (!rawSeg) return true;
    if (rawSeg === "." || rawSeg === "..") return true;
    try {
      const decoded = decodeURIComponent(rawSeg);
      if (
        decoded === "." ||
        decoded === ".." ||
        decoded.includes("/") ||
        decoded.includes("\\") ||
        CONTROL_OR_BACKSLASH_RE.test(decoded)
      ) {
        return true;
      }
    } catch {
      return true;
    }
  }
  return false;
}

/**
 * Strictly validates and normalizes an `rsshub://<namespace>/<path>` URI.
 * Rejects path traversal (`..`, `.`), double slashes (`//`), control chars, credentials,
 * and internal/admin namespaces (`/api/*`, `/__internal/*`).
 */
export function parseSafeRssHubUrl(raw: string | null | undefined): ParsedRssHubRoute | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed || CONTROL_OR_BACKSLASH_RE.test(trimmed)) return null;

  const match = RSSHUB_GRAMMAR_RE.exec(trimmed);
  if (!match) return null;

  const namespace = match[1].toLowerCase();
  if (BLOCKED_RSSHUB_NAMESPACES.has(namespace)) return null;

  const rawRest = match[2];
  const queryIndex = rawRest.indexOf("?");
  const rawPathname = queryIndex >= 0 ? rawRest.slice(0, queryIndex) : rawRest;
  const rawQuery = queryIndex >= 0 ? rawRest.slice(queryIndex + 1) : "";

  const normalizedPathname = rawPathname.replace(/\/+$/, "");
  if (!normalizedPathname || hasUnsafePathSegments(normalizedPathname)) {
    return null;
  }

  // Block `/__internal/...` style internal probes in the first segment too
  const firstSegment = normalizedPathname.split("/")[0]?.toLowerCase() ?? "";
  if (firstSegment === "__internal") {
    return null;
  }

  let normalizedQuery = "";
  if (queryIndex >= 0) {
    if (!rawQuery || CONTROL_OR_BACKSLASH_RE.test(rawQuery) || /\s/.test(rawQuery)) {
      return null;
    }
    normalizedQuery = `?${rawQuery}`;
  }

  const routePath = `/${namespace}/${normalizedPathname}${normalizedQuery}`;
  const canonicalUrl = `${RSSHUB_SCHEME_PREFIX}${namespace}/${normalizedPathname}${normalizedQuery}`;
  const mapped = RSSHUB_NAMESPACE_ORIGIN_MAP[namespace] ?? null;

  return {
    canonicalUrl,
    namespace,
    routePath,
    upstreamSiteUrl: mapped?.siteUrl ?? null,
    siteDomain: mapped?.siteDomain ?? null,
  };
}

/**
 * Converts an RSSHub route path such as `/sspai/index` or `/github/trending/daily/any`
 * into a validated canonical `rsshub://...` URL.
 */
export function normalizeRssHubRoutePathToUrl(routePath: string | null | undefined): string | null {
  if (typeof routePath !== "string") return null;
  const trimmed = routePath.trim();
  if (!trimmed) return null;
  if (isRssHubUrl(trimmed)) {
    return parseSafeRssHubUrl(trimmed)?.canonicalUrl ?? null;
  }
  const withoutLeadingSlashes = trimmed.replace(/^\/+/, "");
  if (!withoutLeadingSlashes) return null;
  return parseSafeRssHubUrl(`${RSSHUB_SCHEME_PREFIX}${withoutLeadingSlashes}`)?.canonicalUrl ?? null;
}

/**
 * Derives a canonical public HTTPS upstream `site_url` and `site_domain` for an RSSHub route.
 * Never returns `rsshub://` or internal container hosts (`rsshub.internal`, `localhost`, etc.).
 */
export function resolveRssHubUpstreamOrigin(
  namespace: string,
  parsedSiteUrl?: string | null
): { siteUrl: string | null; siteDomain: string | null } {
  const candidate = (parsedSiteUrl || "").trim();
  if (candidate && isSafePublicHttpUrl(candidate)) {
    try {
      const parsed = new URL(candidate);
      const host = parsed.hostname.toLowerCase();
      if (host !== "rsshub.app" && !host.endsWith(".rsshub.app")) {
        return {
          siteUrl: parsed.toString(),
          siteDomain: host.replace(/^www\./, ""),
        };
      }
    } catch {
      // Fall through to protocol map
    }
  }
  const mapped = RSSHUB_NAMESPACE_ORIGIN_MAP[namespace.toLowerCase()];
  if (mapped) {
    return { siteUrl: mapped.siteUrl, siteDomain: mapped.siteDomain };
  }
  return { siteUrl: null, siteDomain: null };
}

/**
 * Protocol-level multi-user platform route discovery for standard platforms where HTML pages
 * frequently omit `<link rel="alternate">` (YouTube, GitHub, Telegram, Bilibili, Reddit, Medium, Substack).
 */
export function matchProtocolRssHubRoutes(targetUrl: string): ProtocolRssHubRouteMatch[] {
  let parsed: URL;
  try {
    parsed = new URL(targetUrl);
  } catch {
    return [];
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return [];

  const host = parsed.hostname.toLowerCase().replace(/^www\./, "");
  const segs = parsed.pathname.split("/").filter(Boolean);
  const matches: ProtocolRssHubRouteMatch[] = [];
  const seen = new Set<string>();

  const push = (item: ProtocolRssHubRouteMatch) => {
    const key = item.feedUrl.toLowerCase();
    if (seen.has(key)) return;
    if (item.transport === "rsshub" && !parseSafeRssHubUrl(item.feedUrl)) return;
    if (item.transport === "direct_rss" && !isSafePublicHttpUrl(item.feedUrl)) return;
    seen.add(key);
    matches.push(item);
  };

  // YouTube channels & @handles
  if (host === "youtube.com" || host === "m.youtube.com") {
    if (segs.length >= 1 && segs[0].startsWith("@") && segs[0].length >= 2) {
      const handle = segs[0];
      push({
        feedUrl: `rsshub://youtube/user/${handle}`,
        title: `YouTube · ${handle}`,
        subtitle: `Videos from ${handle} on YouTube`,
        siteUrl: `https://www.youtube.com/${handle}`,
        siteDomain: "youtube.com",
        sourceKind: "video",
        transport: "rsshub",
      });
    } else if (segs.length >= 2 && segs[0] === "channel" && /^UC[A-Za-z0-9_-]{10,40}$/.test(segs[1])) {
      push({
        feedUrl: `rsshub://youtube/channel/${segs[1]}`,
        title: `YouTube Channel`,
        subtitle: `Channel ${segs[1]} videos`,
        siteUrl: `https://www.youtube.com/channel/${segs[1]}`,
        siteDomain: "youtube.com",
        sourceKind: "video",
        transport: "rsshub",
      });
    }
  }

  // GitHub trending, repositories (releases/commits/issues), and user repos
  if (host === "github.com") {
    if (segs[0] === "trending") {
      const lang = segs[1] || "any";
      push({
        feedUrl: `rsshub://github/trending/daily/${encodeURIComponent(lang)}`,
        title: lang === "any" ? "GitHub Trending" : `GitHub Trending · ${lang}`,
        subtitle: "Daily trending repositories on GitHub",
        siteUrl: `https://github.com/trending${lang === "any" ? "" : `/${encodeURIComponent(lang)}`}`,
        siteDomain: "github.com",
        sourceKind: "channel",
        transport: "rsshub",
      });
    } else if (
      segs.length >= 2 &&
      /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,38}$/.test(segs[0]) &&
      /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,99}$/.test(segs[1]) &&
      !["topics", "explore", "settings", "orgs", "marketplace", "sponsors", "features"].includes(
        segs[0].toLowerCase()
      )
    ) {
      const owner = segs[0];
      const repo = segs[1].replace(/\.git$/i, "");
      const repoSite = `https://github.com/${owner}/${repo}`;
      push({
        feedUrl: `rsshub://github/release/${owner}/${repo}`,
        title: `${owner}/${repo} Releases`,
        subtitle: "Repository releases on GitHub",
        siteUrl: `${repoSite}/releases`,
        siteDomain: "github.com",
        sourceKind: "feed",
        transport: "rsshub",
      });
      push({
        feedUrl: `rsshub://github/issue/${owner}/${repo}`,
        title: `${owner}/${repo} Issues`,
        subtitle: "Repository issues on GitHub",
        siteUrl: `${repoSite}/issues`,
        siteDomain: "github.com",
        sourceKind: "feed",
        transport: "rsshub",
      });
    } else if (
      segs.length === 1 &&
      /^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(segs[0]) &&
      !["topics", "explore", "settings", "marketplace", "sponsors", "features", "pricing"].includes(
        segs[0].toLowerCase()
      )
    ) {
      push({
        feedUrl: `rsshub://github/repos/${segs[0]}`,
        title: `${segs[0]} · GitHub Repos`,
        subtitle: `Public repositories by ${segs[0]}`,
        siteUrl: `https://github.com/${segs[0]}`,
        siteDomain: "github.com",
        sourceKind: "channel",
        transport: "rsshub",
      });
    }
  }

  // Telegram public channels (`t.me/<channel>` or `t.me/s/<channel>`)
  if (host === "t.me" || host === "telegram.me") {
    const channel = segs[0] === "s" ? segs[1] : segs[0];
    if (channel && /^[a-zA-Z][a-zA-Z0-9_]{3,31}$/.test(channel)) {
      push({
        feedUrl: `rsshub://telegram/channel/${channel}`,
        title: `Telegram · @${channel}`,
        subtitle: `Public Telegram channel t.me/${channel}`,
        siteUrl: `https://t.me/${channel}`,
        siteDomain: "t.me",
        sourceKind: "channel",
        transport: "rsshub",
      });
    }
  }

  // Bilibili creator space (`space.bilibili.com/<uid>`)
  if (host === "space.bilibili.com" && segs.length >= 1 && /^\d{1,16}$/.test(segs[0])) {
    push({
      feedUrl: `rsshub://bilibili/user/video/${segs[0]}`,
      title: `Bilibili · UID ${segs[0]}`,
      subtitle: "Creator video uploads on Bilibili",
      siteUrl: `https://space.bilibili.com/${segs[0]}`,
      siteDomain: "bilibili.com",
      sourceKind: "video",
      transport: "rsshub",
    });
  }

  // Reddit subreddit (`reddit.com/r/<sub>`)
  if (
    (host === "reddit.com" || host === "old.reddit.com") &&
    segs.length >= 2 &&
    segs[0].toLowerCase() === "r" &&
    /^[a-zA-Z0-9_]{2,30}$/.test(segs[1])
  ) {
    push({
      feedUrl: `rsshub://reddit/subreddit/${segs[1]}`,
      title: `r/${segs[1]}`,
      subtitle: `Subreddit posts from r/${segs[1]}`,
      siteUrl: `https://www.reddit.com/r/${segs[1]}`,
      siteDomain: "reddit.com",
      sourceKind: "channel",
      transport: "rsshub",
    });
  }

  // Medium writer (`medium.com/@user`)
  if (host === "medium.com" && segs.length >= 1 && segs[0].startsWith("@") && segs[0].length >= 2) {
    const user = segs[0].slice(1);
    push({
      feedUrl: `rsshub://medium/user/${encodeURIComponent(user)}`,
      title: `Medium · @${user}`,
      subtitle: `Articles by @${user} on Medium`,
      siteUrl: `https://medium.com/@${encodeURIComponent(user)}`,
      siteDomain: "medium.com",
      sourceKind: "writer",
      transport: "rsshub",
    });
  }

  // Substack publication (`<pub>.substack.com`)
  if (host.endsWith(".substack.com") && host !== "www.substack.com") {
    const pub = host.slice(0, -".substack.com".length);
    if (/^[a-z0-9][a-z0-9-]{0,62}$/.test(pub)) {
      push({
        feedUrl: `https://${pub}.substack.com/feed`,
        title: pub,
        subtitle: `Substack newsletter at ${pub}.substack.com`,
        siteUrl: `https://${pub}.substack.com`,
        siteDomain: host,
        sourceKind: "newsletter",
        transport: "direct_rss",
      });
    }
  }

  return matches;
}
