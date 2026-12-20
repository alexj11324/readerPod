const ALWAYS_TRACKING_QUERY_PARAMS = new Set<string>([
  "fbclid",
  "gclid",
  "lrh",
  "refid",
  "mc_cid",
  "mc_eid",
  "ref",
  "ref_src",
  "ref_url",
  "sfnsn",
  "spm",
]);

const X_INTERFACE_QUERY_PARAMS = new Set<string>(["s", "lang", "locale", "hl", "source"]);

const SENSITIVE_QUERY_KEY_RE =
  /(?:token|signature|session|secret|password|passwd|credential|nonce|oauth|api[-_]?key|access[-_]?key|private[-_]?key|auth|expires?|(?:^|[_-])sig(?:$|[_-])|(?:^|[_-])key(?:$|[_-])|(?:^|[_-])code(?:$|[_-])|(?:^|[_-])state(?:$|[_-]))/i;

export function shouldStripArticleQueryParam(key: string, hostname = ""): boolean {
  const lowerKey = key.toLowerCase();
  if (lowerKey.startsWith("utm_")) return true;
  if (ALWAYS_TRACKING_QUERY_PARAMS.has(lowerKey)) return true;
  if (SENSITIVE_QUERY_KEY_RE.test(lowerKey)) return true;
  const host = hostname.toLowerCase().replace(/^www\./, "");
  if ((host === "x.com" || host === "twitter.com") && X_INTERFACE_QUERY_PARAMS.has(lowerKey)) return true;
  // Medium decorates RSS-canonical article URLs with tracking state such as
  // `?source=rss-<hash>------2`; unlike publisher-specific print/web edition parameters,
  // it never selects a different work.
  if ((host === "medium.com" || host.endsWith(".medium.com")) && lowerKey === "source") return true;
  return false;
}

/** Removes credentials, fragments, tracking parameters, and secret-bearing query parameters.
 * Content-selecting query parameters are preserved because many publishers address articles
 * through them (for example `/article?pg=123` or localized `?lang=` variants). */
export function sanitizeArticleUrlForPersistence(rawUrl: string): string | null {
  const trimmed = rawUrl.trim();
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    parsed.username = "";
    parsed.password = "";
    parsed.hash = "";
    for (const key of Array.from(parsed.searchParams.keys())) {
      if (shouldStripArticleQueryParam(key, parsed.hostname)) parsed.searchParams.delete(key);
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

/** Audit-only rows and Substack section indexes never occupy bibliography slots. */
export function isExcludedAuthorWork(kind?: string | null, url?: string | null): boolean {
  if (kind?.trim().toLowerCase() === "excluded_non_article") return true;
  if (!url || !/\.substack\.com/i.test(url)) return false;
  try {
    const parsed = new URL(url);
    return /\.substack\.com\.?$/i.test(parsed.hostname) && /^\/s\//i.test(parsed.pathname);
  } catch {
    return false;
  }
}

// Author history only. Direct reader imports and RSS remain available.
export function isRetiredSubstackArchive(raw: string): boolean {
  try {
    const url = new URL(raw);
    return /^https?:$/.test(url.protocol) &&
      (/(?:^|\.)substack\.com\.?$/i.test(url.hostname) || url.pathname.replace(/\/+$/, "") === "/api/v1/archive");
  } catch { return false; }
}
