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

export function publisherHost(value: string) {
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
export function substackChannel(generator: string | null | undefined, ...urls: string[]) {
  return urls.some(url => rssOnly(url)) ||
    /^(?:substack|https?:\/\/(?:www\.)?substack\.com\/?)$/i.test(generator?.trim() || "");
}

// The registry stores only positive evidence from trusted directory entries
// or their channel documents. A timeout, 304 or competing poll cannot erase it.
// Return a snapshot to check a whole batch without a request per URL.
const lastKnownRssOnlyByBucket = new WeakMap<R2Bucket, ReadonlySet<string>>();

export async function rssOnlyOrigins(bucket?: R2Bucket, discovered: string[] = []): Promise<ReadonlySet<string>> {
  const additions = discovered.map(publisherHost).filter(host => !rssOnly(host) &&
    host.length <= 253 && /^(?:[a-z0-9-]+\.)+[a-z0-9-]+$/.test(host));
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
      if (bucket) lastKnownRssOnlyByBucket.set(bucket, merged);
      return merged;
    }
    if (obj && !obj.etag) throw new Error("missing_rss_registry_etag");
    const written = await bucket.put(KEY, JSON.stringify([...hosts].sort()), {
      onlyIf: obj ? { etagMatches: obj.etag } : { etagDoesNotMatch: "*" },
      httpMetadata: { contentType: "application/json" },
    });
    if (written) {
      const merged = new Set([...verified, ...hosts]);
      lastKnownRssOnlyByBucket.set(bucket, merged);
      return merged;
    }
  }
  throw new Error("rss_registry_changed");
}

export function rssOnlyItem(item: { canonical_url: string; source_domain: string }, facts: ReadonlySet<string>) {
  return rssOnly(item.source_domain, facts) || rssOnly(item.canonical_url, facts);
}
