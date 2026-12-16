// An immutable publication is admission evidence, not a lease on future
// availability. Confirm the exact candidates still have public rights before
// issuing cards, text, or a fresh receipt. This is a read-only request-local
// check; no reader, history, origin fetch or classifier enters this path.
import type { DiscoverEnv, DiscoverCatalogSnapshot as Snapshot, DiscoverCatalogArticle as Item } from "./discover";
import { matchesCatalogJevEvidence } from "./jev";
import { activeReadingSources, canReadLink, revalidateArticles, type CurrentCatalogBinding } from "./reading-catalog";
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
  // Home must combine unknown public results with independent reader
  // exclusions before it can say a sparse recommendation set is exhausted.
  unresolved?: Set<string>,
  view?: { publishedIndex?: ReadonlyMap<string,Item|null>; signal?:AbortSignal; saveBindings?: Map<string,CurrentCatalogBinding> },
): Promise<ReadingFilter | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true") return () => true;
  try {
    const wanted = new Set(candidates.map(exactUrl).filter(Boolean));
    if (wanted.size > maximum) return null;
    const selected = new Map<string, Item | null>();
    if (view?.publishedIndex) {
      for (const url of wanted) selected.set(url,view.publishedIndex.get(url) ?? null);
    } else {
      for (const row of snapshot.items) {
        const url = row.canonical_url;
        if (wanted.has(url)) selected.set(url, selected.has(url) ? null : row);
      }
    }
    const daily: Item[] = [], imported: Item[] = [], episodes: Item[] = [];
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
      if (await matchesCatalogJevEvidence(row, row)) (row.catalog_source_id ? imported : daily).push(row);
    }
    // Intake can advance its raw day before publication catches up. Never
    // substitute the new raw day for old evidence, or let a missing witness
    // make an independently provable work disappear. The checks share no
    // authority: the directory cannot clear an imported row or vice versa.
    const day = snapshot.daily_run_date || "";
    type Lane = { items: Item[]; response: Promise<Set<string>> };
    const lanes: Lane[] = [];
    if (imported.length) lanes.push({ items: imported, response: revalidateArticles(env, day, imported, undefined, true, view?.signal, view?.saveBindings) });
    if (daily.length || episodes.length) {
      const directory = activeReadingSources(env).then(check => {
        if (!check) throw new Error("reading_sources_unavailable");
        return check;
      });
      if (daily.length) {
        const lane: Lane = { items: daily, response: directory.then(check => {
          // A current directory denial is definitive even if the old day’s
          // raw witness is unavailable. Only the remaining rows can be unknown.
          lane.items = daily.filter(item => check(item));
          return revalidateArticles(env, day, lane.items, check);
        }) };
        lanes.push(lane);
      }
      if (episodes.length) lanes.push({ items: episodes, response: directory.then(check => new Set(episodes
        .filter(item => check(item)).map(item => item.canonical_url))) });
    }
    const approved = new Set<string>();
    let unknown = false;
    const results = await Promise.allSettled(lanes.map(lane => lane.response));
    for (const [position, result] of results.entries()) {
      if (result.status === "rejected") {
        unknown = true;
        if (unresolved) for (const item of lanes[position].items) unresolved.add(item.canonical_url);
      } else for (const url of result.value) approved.add(url);
    }
    // If no positive could be returned, distinguish unavailable from a
    // definitive negative. Single-body reads always check exactly one lane.
    if (!unresolved && unknown && !approved.size) return null;
    return card => approved.has(exactUrl(card));
  } catch {
    // No fallback to the cached edition, guest inventory or a fresh scrape.
    return null;
  }
}

// A Section cursor counts examined rows and a Related response has no way
// to resume midway. A partial positive must not consume an unknown row.
// Keep the requested window uncommitted so its existing cursor can retry.
export async function wholeWindowAuthority(env: DiscoverEnv, snapshot: Snapshot, candidates: Card[]) {
  const unresolved = new Set<string>();
  const check = await servingAuthority(env, snapshot, candidates, unresolved);
  return unresolved.size ? null : check;
}

export async function bodyAuthority(
  env: DiscoverEnv, snapshot: Snapshot | null, url: string, saveBindings?: Map<string,CurrentCatalogBinding>,
) {
  if (!snapshot?.items.some(row => row.canonical_url === url && isAcceptedReading(row))) return false;
  const candidate = { canonical_url: url };
  const check = await servingAuthority(env, snapshot, [candidate], undefined, saveBindings ? {saveBindings} : undefined);
  return check ? check(candidate) : null;
}
