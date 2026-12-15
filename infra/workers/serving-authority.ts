// An immutable publication is admission evidence, not a lease on future
// availability. Confirm the exact candidates still have public rights before
// issuing cards, text, or a fresh receipt. This is a read-only request-local
// check; no reader, history, origin fetch or classifier enters this path.
import type { DiscoverEnv, DiscoverCatalogSnapshot as Snapshot, DiscoverCatalogArticle as Item } from "./discover";
import { matchesCatalogJevEvidence } from "./jev";
import { activeReadingSources, canReadLink, revalidateArticles } from "./reading-catalog";
import { chartEpisode, isAcceptedReading, type ReadingFilter } from "./public-reading";

type Card = Parameters<ReadingFilter>[0];
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const maximum = 200; // the existing protected reading-candidates batch size
export const canCheckTogether = (rows: unknown[]) => rows.length <= maximum;

function exactUrl(card: Card) {
  const url = card.canonical_url || card.url;
  return typeof url === "string" && (!card.url || card.url === url) ? url : "";
}

// Resolve only rows already bound to the published edition. A Django overlay
// or client-supplied URL can narrow a proof request, never provide a grant.
// null = unknown authority (retry); an affirmed empty set = exclude all.
export async function servingAuthority(
  env: DiscoverEnv, snapshot: Snapshot, candidates: Card[],
): Promise<ReadingFilter | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true") return () => true;
  try {
    const wanted = new Set(candidates.map(exactUrl).filter(Boolean));
    if (wanted.size > maximum) return null;
    const selected = new Map<string, Item | null>();
    for (const row of snapshot.items) {
      const url = row.canonical_url;
      if (wanted.has(url)) selected.set(url, selected.has(url) ? null : row);
    }
    const articles: Item[] = [], episodes: Item[] = [];
    for (const row of selected.values()) {
      if (!row) continue;
      if (row.content_kind === "podcast_episode") {
        if (chartEpisode(row) && row.daily_feed_key && snapshot.podcast_sources_checked) episodes.push(row);
        continue;
      }
      if (!isAcceptedReading(row) || !canReadLink(row, env)) continue;
      if (row.catalog_source_id
        ? !uuid.test(row.id) || !uuid.test(row.catalog_source_id)
        : !row.daily_feed_key || !row.source_slug || !snapshot.daily_run_date) continue;
      if (await matchesCatalogJevEvidence(row, row)) articles.push(row);
    }
    const directory = episodes.length ? await activeReadingSources(env) : undefined;
    if (episodes.length && !directory) return null;
    const approved = await revalidateArticles(env, snapshot.daily_run_date || "", articles, directory);
    for (const item of episodes) if (directory?.(item)) approved.add(item.canonical_url);
    return card => approved.has(exactUrl(card));
  } catch {
    // No fallback to the cached edition, guest inventory or a fresh scrape.
    return null;
  }
}

export async function bodyAuthority(env: DiscoverEnv, snapshot: Snapshot | null, url: string) {
  if (!snapshot?.items.some(row => row.canonical_url === url && isAcceptedReading(row))) return false;
  const candidate = { canonical_url: url };
  const check = await servingAuthority(env, snapshot, [candidate]);
  return check ? check(candidate) : null;
}
