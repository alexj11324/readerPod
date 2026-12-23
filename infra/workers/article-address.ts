import { validateSafePublicHttpUrl } from "./url-safety";
import { publisherHost, rssOnly } from "./rss-only";

// Single-source verified first-party publisher host aliases (parity-tested with
// backend/apps/discovery/public_metadata.py). Never rewrite canonical URLs in
// place; use this strictly for first-party host authority and safe redirects.
export const VERIFIED_PUBLISHER_HOST_ALIASES: Readonly<Record<string, string>> = {
  "bbc.co.uk": "bbc.com",
  "news.bbc.co.uk": "bbc.com",
  "edition.cnn.com": "cnn.com",
  "amp.cnn.com": "cnn.com",
  "uk.reuters.com": "reuters.com",
  "ca.reuters.com": "reuters.com",
  "vitalik.eth.limo": "vitalik.ca",
};

// Shared multi-tenant hosting roots must never grant first-party authority over
// arbitrary tenant subdomains (e.g., alice.github.io is not owned by github.io).
export const SHARED_MULTI_TENANT_HOSTS: ReadonlySet<string> = new Set([
  "substack.com",
  "medium.com",
  "github.io",
  "wordpress.com",
  "blogspot.com",
  "ghost.io",
  "beehiiv.com",
  "notion.site",
  "pages.dev",
  "vercel.app",
  "netlify.app",
  "feedburner.com",
]);

const SECOND_LEVEL_TLDS = new Set(["co", "com", "org", "net", "gov", "edu", "ac", "ne", "or"]);
const BARE_DOMAIN_RE = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const UNSAFE_PERCENT_ENCODING_RE = /%(?![0-9a-f]{2})|%25|%2f|%5c|%00|%2e|%0[0-9a-f]|%1[0-9a-f]|%7f/i;
const DISALLOWED_ARTICLE_PATH_RE =
  /[?#\\]|\/\/|\/(?:account|auth|admin|api|login|members?|preview|private|signin|sign-in|subscribe|unlock|wp-admin)(?:\/|$)/i;
const NON_ARTICLE_EXT_RE = /\.(?:pdf|xml|rss|atom|json|zip|mp[34]|mov|jpg|jpeg|gif|png|webp)$/i;

function isBarePublicSuffix(host: string): boolean {
  const labels = host.split(".");
  return labels.length < 2 || (labels.length === 2 && labels[1].length === 2 && SECOND_LEVEL_TLDS.has(labels[0]));
}

function normalizeBareDomain(raw: string): string {
  const trimmed = (raw || "").trim().toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  if (!trimmed || trimmed.length > 253 || !BARE_DOMAIN_RE.test(trimmed)) return "";
  return trimmed;
}

export function canonicalPublisherHost(value: string): string {
  const rawHost = value.includes("://") ? publisherHost(value) : normalizeBareDomain(value);
  if (!rawHost) return "";
  return VERIFIED_PUBLISHER_HOST_ALIASES[rawHost] ?? rawHost;
}

export function hostMatchesPublisher(hostOrUrl: string, domain: string): boolean {
  const rawHost = hostOrUrl.includes("://") ? publisherHost(hostOrUrl) : normalizeBareDomain(hostOrUrl);
  const baseDomain = normalizeBareDomain(domain);
  if (!rawHost || !baseDomain) return false;
  const articleCanonical = VERIFIED_PUBLISHER_HOST_ALIASES[rawHost] ?? rawHost;
  const domainCanonical = VERIFIED_PUBLISHER_HOST_ALIASES[baseDomain] ?? baseDomain;
  if (articleCanonical === domainCanonical) return true;
  if (
    SHARED_MULTI_TENANT_HOSTS.has(baseDomain) ||
    SHARED_MULTI_TENANT_HOSTS.has(domainCanonical) ||
    isBarePublicSuffix(baseDomain) ||
    isBarePublicSuffix(domainCanonical)
  ) {
    return false;
  }
  return articleCanonical.endsWith("." + domainCanonical) || rawHost.endsWith("." + baseDomain);
}

// Allow valid UTF-8 percent-encoded international slugs (e.g. sj%C3%B6gren, m%C3%BCller)
// while strictly blocking malformed %, encoded slashes/backslashes/nulls/dots,
// double-encoding (%25), control characters, and encoded path-smuggling.
export function decodeSafePublicPath(pathname: string): string | null {
  if (!pathname || pathname.length <= 1) return null;
  if (UNSAFE_PERCENT_ENCODING_RE.test(pathname)) return null;
  let decoded: string;
  try {
    decoded = decodeURIComponent(pathname);
  } catch {
    return null;
  }
  if (/[\u0000-\u001f\u007f]/.test(decoded)) return null;
  if (/(?:^|\/)\.\.?(?:\/|$)/.test(decoded)) return null;
  return decoded;
}

// An authenticated source may nominate articles on its own host. Cross-site
// references retain the smaller, reviewed path registry. Never authorize a URL
// supplied directly by a reader or an arbitrary queue message.
export function publicArticleUrl(url: string) {
  if (!url || url.length > 2048) return false;
  const check = validateSafePublicHttpUrl(url);
  if (!check.ok) return false;
  const u = check.url;
  if (
    u.href !== url || u.protocol !== "https:" || u.port || u.search || u.hash ||
    !u.hostname.includes(".") || /^[\d.]+$/.test(u.hostname) || u.hostname.endsWith(".") || u.hostname.includes(":") ||
    rssOnly(u.hostname)
  ) {
    return false;
  }
  const decodedPath = decodeSafePublicPath(u.pathname);
  if (!decodedPath) return false;
  return !DISALLOWED_ARTICLE_PATH_RE.test(url.slice(8)) &&
    !DISALLOWED_ARTICLE_PATH_RE.test(decodedPath) &&
    !NON_ARTICLE_EXT_RE.test(u.pathname) &&
    !NON_ARTICLE_EXT_RE.test(decodedPath);
}

export function firstPartyArticle(url: string, domain: string) {
  return publicArticleUrl(url) && !!domain && hostMatchesPublisher(url, domain);
}

// The deduplication key has no trailing slash. Keep only a formatting
// hint from the actual first-party permalink, never a second arbitrary URL.
export function publisherAddress(key: string, slash?: boolean) {
  return slash === true && !key.endsWith("/") && publicArticleUrl(key) ? key + "/" : key;
}

function parseHttpsRedirectTarget(current: URL, location: string): URL | null {
  if (location.startsWith("/") && !location.startsWith("//")) {
    try {
      const resolved = new URL(location, current.origin);
      return resolved.origin === current.origin ? resolved : null;
    } catch {
      return null;
    }
  }
  if (!location.startsWith("https://")) return null;
  try {
    const resolved = new URL(location);
    return resolved.href === location ? resolved : null;
  } catch {
    return null;
  }
}

// Accept a single spelling change in each dimension. Construct the allowed
// destinations from the approved address. Never request an arbitrary Location.
export function articleRedirect(
  initial: URL, current: URL, status: number, location: string | null, firstParty?: string,
): URL | null {
  if (!location || ![301, 302, 307, 308].includes(status)) return null;
  const path = current.pathname;
  const slash = path.endsWith("/") ? path.slice(0, -1) : path + "/";
  const canAdjustSlash = path === initial.pathname;
  if (canAdjustSlash && (location === slash || location === current.origin + slash)) {
    return new URL(current.origin + slash);
  }
  if (!firstParty || (status !== 301 && status !== 308)) return null;
  const target = parseHttpsRedirectTarget(current, location);
  if (!target || target.href === current.href || !firstPartyArticle(target.href, firstParty)) return null;

  // Same-hostname 301/308 canonical permalink redirect (at most one path change).
  if (target.hostname === current.hostname) {
    return canAdjustSlash ? target : null;
  }

  // Host change: allow at most one hop to www./non-www. or a verified host alias
  // sharing the same canonical publisher identity (e.g. bbc.co.uk <-> bbc.com,
  // edition.cnn.com <-> www.cnn.com), without arbitrary path changes.
  if (current.hostname !== initial.hostname) return null;
  const currentCanonical = canonicalPublisherHost(current.hostname);
  const targetCanonical = canonicalPublisherHost(target.hostname);
  if (!currentCanonical || currentCanonical !== targetCanonical) return null;
  const sameOrSlashPath = target.pathname === path || (canAdjustSlash && target.pathname === slash);
  return sameOrSlashPath ? target : null;
}
