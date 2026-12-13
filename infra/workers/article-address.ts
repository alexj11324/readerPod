import { validateSafePublicHttpUrl } from "./url-safety";
import { publisherHost, rssOnly } from "./rss-only";

// An authenticated source may nominate articles on its own host. Cross-site
// references retain the smaller, reviewed path registry. Never authorize a URL
// supplied directly by a reader or an arbitrary queue message.
export function publicArticleUrl(url: string) {
  if (!url || url.length > 2048) return false;
  const check = validateSafePublicHttpUrl(url);
  if (!check.ok) return false;
  const u = check.url;
  return u.href === url && u.protocol === "https:" && !u.port && !u.search && !u.hash &&
    u.hostname.includes(".") && !/^[\d.]+$/.test(u.hostname) && !u.hostname.endsWith(".") && !u.hostname.includes(":") &&
    !rssOnly(u.hostname) &&
    u.pathname.length > 1 && !/[?#%\\]|\/\/|\/(?:account|auth|admin|api|login|members?|preview|private|signin|sign-in|subscribe|unlock|wp-admin)(?:\/|$)/i.test(url.slice(8)) &&
    !/\.(?:pdf|xml|rss|atom|json|zip|mp[34]|mov|jpg|jpeg|gif|png|webp)$/i.test(u.pathname);
}

export function firstPartyArticle(url: string, domain: string) {
  return publicArticleUrl(url) && !!domain &&
    publisherHost(url) === domain.trim().toLowerCase().replace(/^www\./, "");
}

// The deduplication key has no trailing slash. Keep only a formatting
// hint from the actual first-party permalink, never a second arbitrary URL.
export function publisherAddress(key: string, slash?: boolean) {
  return slash === true && !key.endsWith("/") && publicArticleUrl(key) ? key + "/" : key;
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
  if (!firstParty || current.hostname !== initial.hostname || (status !== 301 && status !== 308)) return null;
  const host = current.hostname;
  const alias = new URL(current);
  alias.hostname = host.startsWith("www.") ? host.slice(4) : "www." + host;
  if (canAdjustSlash && location === alias.origin + slash) alias.pathname = slash;
  return alias.href === location && firstPartyArticle(alias.href, firstParty) ? alias : null;
}
