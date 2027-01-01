// Platform is independent of the publisher's editorial category. The initial
// custom hosts are verified by exact channel generators on 2026-12-13, so
// the rule also applies to work issued before platform discovery shipped.
const verified = new Set([
  "afterbabel.com", "asimov.press", "astralcodexten.com", "construction-physics.com",
  "dropsitenews.com", "experimental-history.com", "honest-broker.com", "lennysnewsletter.com",
  "newsletter.pragmaticengineer.com", "noahpinion.blog", "sinocism.com", "slowboring.com",
  "thebulwark.com", "vittlesmagazine.com", "volts.wtf",
]);
const KEY = "discover/rss-only/v1.json";

// Shared non-Substack hosting/syndication/index hosts must never be learned into
// the RSS-only registry via redirects or cross-host feed observations.
const NON_SUBSTACK_SHARED_PLATFORMS = new Set([
  "feedburner.com",
  "feeds.feedburner.com",
  "wordpress.com",
  "blogspot.com",
  "medium.com",
  "github.io",
  "ghost.io",
  "beehiiv.com",
  "notion.site",
  "pages.dev",
  "vercel.app",
  "netlify.app",
  "bsky.app",
  "public.api.bsky.app",
  "bing.com",
  "hn.algolia.com",
]);

function isNativeSubstackHost(value: string): boolean {
  return /(?:^|\.)substack\.com$/.test(publisherHost(value));
}

function isSubstackGenerator(generator: string | null | undefined): boolean {
  return /^(?:substack|https?:\/\/(?:www\.)?substack\.com\/?)$/i.test(generator?.trim() || "");
}

function isNonSubstackSharedPlatform(host: string): boolean {
  return NON_SUBSTACK_SHARED_PLATFORMS.has(host) ||
    [...NON_SUBSTACK_SHARED_PLATFORMS].some(root => host.endsWith("." + root));
}

const SIMPLE_HTTP_HOST_RE = /^https?:\/\/([A-Za-z0-9.-]+)(?:[/?#]|$)/;

export function publisherHost(value: string) {
  const simpleMatch = SIMPLE_HTTP_HOST_RE.exec(value);
  if (simpleMatch) {
    return simpleMatch[1].toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  }
  try {
    const hostname = value.includes("://") ? new URL(value).hostname : value;
    return hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  } catch { return ""; }
}

export function rssOnly(value: string, learned?: ReadonlySet<string>) {
  const host = publisherHost(value);
  return /(?:^|\.)substack\.com$/.test(host) || verified.has(host) || learned?.has(host) === true;
}

// Never infer a platform from the feed title, article links or inline images.
// Guard against cross-host redirect contamination: if a non-Substack feed URL
// redirects to a different independent custom domain (not native *.substack.com),
// neither that foreign host nor its <generator> may poison the requested domain
// (e.g. an independent WordPress archive like slatestarcodex.com redirecting to
// a separate custom Substack publication like astralcodexten.com).
export function substackChannel(generator: string | null | undefined, ...urls: string[]) {
  if (urls.length >= 2) {
    const requested = urls[0];
    const requestedHost = publisherHost(requested);
    if (rssOnly(requested)) return true;
    const redirected = urls.slice(1);
    if (redirected.some(url => isNativeSubstackHost(url))) return true;
    const crossedToForeignCustomHost = redirected.some(url => {
      const targetHost = publisherHost(url);
      return !!requestedHost && !!targetHost && targetHost !== requestedHost && !isNativeSubstackHost(targetHost);
    });
    if (crossedToForeignCustomHost) return false;
  }
  return urls.some(url => rssOnly(url)) || isSubstackGenerator(generator);
}

// Safely determine which custom hosts may be persisted to discover/rss-only/v1.json
// from a feed observation, preventing cross-host redirects from poisoning independent
// non-Substack domains.
export function verifiedRssOnlyOrigins(
  sourceDomain: string,
  requestedFeedUrl: string,
  finalFeedUrl: string,
  generator?: string | null,
): string[] {
  const sourceHost = publisherHost(sourceDomain);
  const requestedHost = publisherHost(requestedFeedUrl);
  const finalHost = publisherHost(finalFeedUrl);
  if (!substackChannel(generator, requestedFeedUrl, finalFeedUrl)) return [];
  const candidates = new Set<string>();
  const sameHost = !requestedHost || !finalHost || requestedHost === finalHost;
  const nativeSubstackRedirect = !!finalHost && isNativeSubstackHost(finalHost);
  if (sourceHost && (sameHost || nativeSubstackRedirect || rssOnly(sourceHost))) {
    if (!isNonSubstackSharedPlatform(sourceHost) && !isNativeSubstackHost(sourceHost)) {
      candidates.add(sourceHost);
    }
  }
  if (finalHost && (sameHost || isSubstackGenerator(generator)) &&
      !isNonSubstackSharedPlatform(finalHost) && !isNativeSubstackHost(finalHost)) {
    candidates.add(finalHost);
  }
  return [...candidates];
}

// The registry stores only positive evidence from trusted directory entries
// or their channel documents. A timeout, 304 or competing poll cannot erase it.
// Return a snapshot to check a whole batch without a request per URL.
const lastKnownRssOnlyByBucket = new WeakMap<R2Bucket, ReadonlySet<string>>();
interface CachedRssOnlyEntry {
  etag: string;
  version?: string;
  size?: number;
  hosts: ReadonlySet<string>;
}
let rssOnlyEtagCache = new WeakMap<R2Bucket, CachedRssOnlyEntry>();

export function resetRssOnlyCacheForTests(): void {
  rssOnlyEtagCache = new WeakMap();
}

export async function rssOnlyOrigins(bucket?: R2Bucket, discovered: string[] = []): Promise<ReadonlySet<string>> {
  const additions = discovered.map(publisherHost).filter(host => !rssOnly(host) &&
    !isNonSubstackSharedPlatform(host) &&
    host.length <= 253 && /^(?:[a-z0-9-]+\.)+[a-z0-9-]+$/.test(host));
  if (bucket && additions.length === 0) {
    const cached = rssOnlyEtagCache.get(bucket);
    let obj: R2ObjectBody | R2Object | null | undefined;
    try {
      obj = cached
        ? await bucket.get(KEY, { onlyIf: { etagDoesNotMatch: cached.etag } })
        : await bucket.get(KEY);
    } catch (error) {
      console.warn("discover_rss_only_read_fallback", error instanceof Error ? error.message : String(error));
      return lastKnownRssOnlyByBucket.get(bucket) ?? new Set(verified);
    }
    if (!obj) {
      rssOnlyEtagCache.delete(bucket);
      const base = new Set(verified);
      lastKnownRssOnlyByBucket.set(bucket, base);
      return base;
    }
    if (!("json" in obj) || typeof obj.json !== "function") {
      if (
        cached &&
        obj.etag === cached.etag &&
        (cached.version === undefined || obj.version === cached.version) &&
        (cached.size === undefined || obj.size === cached.size)
      ) {
        return cached.hosts;
      }
      // Precondition metadata did not match our cached tuple; invalidate and do an unconditional read.
      rssOnlyEtagCache.delete(bucket);
      try {
        obj = await bucket.get(KEY);
      } catch (error) {
        console.warn("discover_rss_only_read_fallback", error instanceof Error ? error.message : String(error));
        return lastKnownRssOnlyByBucket.get(bucket) ?? new Set(verified);
      }
      if (!obj) {
        const base = new Set(verified);
        lastKnownRssOnlyByBucket.set(bucket, base);
        return base;
      }
      if (!("json" in obj) || typeof obj.json !== "function") {
        throw new Error("invalid_rss_only_registry");
      }
    }
    const previous = await obj.json<string[]>();
    if (!Array.isArray(previous) || previous.some(h => typeof h !== "string" || !h || publisherHost(h) !== h)) {
      throw new Error("invalid_rss_only_registry");
    }
    const merged = new Set([...verified, ...previous]);
    lastKnownRssOnlyByBucket.set(bucket, merged);
    if (obj.etag) {
      rssOnlyEtagCache.set(bucket, {
        etag: obj.etag,
        version: obj.version,
        size: obj.size,
        hosts: merged,
      });
    } else {
      rssOnlyEtagCache.delete(bucket);
    }
    return merged;
  }

  for (let i = 0; i < 4; i++) {
    let obj: R2ObjectBody | null | undefined;
    try {
      obj = await bucket?.get(KEY);
    } catch (error) {
      if (additions.length === 0) {
        console.warn("discover_rss_only_read_fallback", error instanceof Error ? error.message : String(error));
        return (bucket && lastKnownRssOnlyByBucket.get(bucket)) ?? new Set(verified);
      }
      throw error;
    }
    const previous = obj ? await obj.json<string[]>() : [];
    if (!Array.isArray(previous) || previous.some(h => typeof h !== "string" || !h || publisherHost(h) !== h)) {
      throw new Error("invalid_rss_only_registry");
    }
    const hosts = new Set([...previous, ...additions]);
    if (!bucket || hosts.size === previous.length) {
      const merged = new Set([...verified, ...hosts]);
      if (bucket) {
        lastKnownRssOnlyByBucket.set(bucket, merged);
        if (obj?.etag) {
          rssOnlyEtagCache.set(bucket, {
            etag: obj.etag,
            version: obj.version,
            size: obj.size,
            hosts: merged,
          });
        }
      }
      return merged;
    }
    if (obj && !obj.etag) throw new Error("missing_rss_registry_etag");
    const written = (await bucket.put(KEY, JSON.stringify([...hosts].sort()), {
      onlyIf: obj ? { etagMatches: obj.etag } : { etagDoesNotMatch: "*" },
      httpMetadata: { contentType: "application/json" },
    })) as R2Object | null;
    if (written) {
      const merged = new Set([...verified, ...hosts]);
      lastKnownRssOnlyByBucket.set(bucket, merged);
      if (written.etag) {
        rssOnlyEtagCache.set(bucket, {
          etag: written.etag,
          version: written.version,
          size: written.size,
          hosts: merged,
        });
      } else {
        rssOnlyEtagCache.delete(bucket);
      }
      return merged;
    }
  }
  throw new Error("rss_registry_changed");
}

export function rssOnlyItem(item: { canonical_url: string; source_domain: string }, facts: ReadonlySet<string>) {
  return rssOnly(item.source_domain, facts) || rssOnly(item.canonical_url, facts);
}
