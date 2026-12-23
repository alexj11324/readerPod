// Feed aliases and Discover share the same URL spelling rules. A comparison
// key is not authority to fetch anything. Do not lowercase case-sensitive paths.
// All keys are lowercase because canonicalizeUrl matches key.toLowerCase().
const TRACKING_QUERY_PARAMS = new Set([
  "traffic_source",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
  "ref",
  "src",
  "ref_src",
  "source",
  "fbclid",
  "gclid",
  "mc_cid",
  "mc_eid",
  // Verified feed/share attribution parameters (e.g., DW ?maca=, NYT ?smid=, Reuters ?taid=&link_source=).
  "maca",
  "smid",
  "ocid",
  "taid",
  "link_source",
  "pk_campaign",
  "pk_kwd",
  // Share/gift tokens stripped so aggregator links canonicalize to clean public URLs
  // (never forward gift tokens to bypass paywalls).
  "unlocked_article_code",
  "accesstoken",
  "view_token",
  "gift_code",
]);

function address(rawUrl: string): URL {
  const parsed = new URL(rawUrl.trim());
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") throw new Error("invalid_scheme");
  parsed.hash = "";
  if (parsed.pathname !== "/" && parsed.pathname.endsWith("/")) {
    parsed.pathname = parsed.pathname.replace(/\/+$/, "");
  }
  return parsed;
}

// Feed subscribers can use significant query values (including source or
// edition). Keep these intact until the actual Discover normalization step.
export function feedEntryIdentity(rawUrl: string) {
  return address(rawUrl).href;
}

// BBC article paths eligible for cosmetic RSS attribution stripping
// (strictly excluding /preview/, /iplayer/, /sounds/, /live/, etc.).
const BBC_ARTICLE_PATH_RE =
  /^\/(?:news|weather|sport|business|innovation|culture|arts|travel|earth|future|worklife)(?:\/[a-z0-9-]+)*\/(?:articles?|resources)\/[a-z0-9][a-z0-9-]*$|^\/(?:news|sport)\/[a-z][a-z0-9-]*-\d{6,}$/i;

// The BBC RSS pair is attribution, not an edition selector. Keep the
// rewrite exact: it never changes the publisher host, grants source authority,
// or removes unknown, duplicate or non-RSS query parameters.
function isBbcNewsRssAttribution(url: URL): boolean {
  return url.protocol === "https:" && !url.port && !url.username && !url.password &&
    /^(?:www\.)?bbc\.(?:co\.uk|com)$/.test(url.hostname) &&
    !/\/preview(?:\/|$)/i.test(url.pathname) &&
    BBC_ARTICLE_PATH_RE.test(url.pathname) &&
    [...url.searchParams].length === 2 &&
    url.searchParams.get("at_medium") === "RSS" &&
    url.searchParams.get("at_campaign") === "rss";
}

export function canonicalizeUrl(rawUrl: string): string | null {
  try {
    const parsed = address(rawUrl);
    if (isBbcNewsRssAttribution(parsed)) parsed.search = "";
    const retainedParams: Array<[string, string]> = [];
    for (const [key, value] of parsed.searchParams.entries()) {
      const lowerKey = key.toLowerCase();
      if (lowerKey.startsWith("utm_") || TRACKING_QUERY_PARAMS.has(lowerKey) || value === "") {
        continue;
      }
      retainedParams.push([key, value]);
    }
    retainedParams.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
    parsed.search = "";
    for (const [key, value] of retainedParams) {
      parsed.searchParams.append(key, value);
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

// Positive feed ownership is exactly one public endpoint. Fragments do not
// reach a publisher, but path/query case may identify a different publication.
// Unexpected credentials/schemes cannot borrow a public feed's authority.
export function directoryFeedKey(rawUrl: string): string {
  try {
    const url = address(rawUrl);
    if (url.username || url.password) return "";
    return url.href;
  } catch {
    return "";
  }
}
