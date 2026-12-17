// An immutable publication is admission evidence, not a lease on future
// availability. Confirm the exact candidates still have public rights before
// issuing cards, text, or a fresh receipt. This is a read-only request-local
// check; no reader, history, origin fetch or classifier enters this path.
import type { DiscoverEnv, DiscoverCatalogSnapshot as Snapshot, DiscoverCatalogArticle as Item } from "./discover";
import { matchesCatalogJevEvidence } from "./jev";
import { activeReadingSources, canReadLink, revalidateArticles } from "./reading-catalog";
import {
  chartEpisode,
  getSnapshotByUrl,
  isAcceptedReading,
  type ActiveReadingSourcesCheck,
  type DiscoverRequestProofCache,
  type ReadingFilter,
} from "./public-reading";
import { rssOnlyOrigins } from "./rss-only";

type Card = Parameters<ReadingFilter>[0];
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const maximum = 200; // the existing protected reading-candidates batch size
export const canCheckTogether = (rows: unknown[]) => rows.length <= maximum;

function exactUrl(card: Card) {
  const url = card.canonical_url || card.url;
  return typeof url === "string" && (!card.url || card.url === url) ? url : "";
}

function authorityEvidenceKey(snapshot: Snapshot, row: Item): string {
  return JSON.stringify([
    snapshot.daily_run_date || "",
    snapshot.run_completed_at || "",
    row.canonical_url,
    row.content_kind || "",
    row.id,
    row.catalog_source_id || "",
    row.daily_feed_key || "",
    row.source_slug || "",
    row.source_domain || "",
    row.jev_intel_version || "",
    row.jev_assessed_at || "",
    row.jev_composite_score ?? null,
    row.jev_standalone_prob ?? null,
    row.jev_evidence_hash || "",
    row.title,
    row.summary,
  ]);
}

function requestActiveReadingSources(
  env: DiscoverEnv,
  loadFacts: () => Promise<ReadonlySet<string>>,
  requestCache?: DiscoverRequestProofCache,
): Promise<ActiveReadingSourcesCheck> {
  const fetchOnce = () => loadFacts().then(facts => activeReadingSources(env, "active", facts)).then(check => {
    if (!check) throw new Error("reading_sources_unavailable");
    return check;
  });
  if (!requestCache) {
    return fetchOnce();
  }
  const existing = requestCache.activeSources;
  if (existing) {
    return existing.then(check => {
      if (!check) throw new Error("reading_sources_unavailable");
      return check;
    });
  }
  const pending = fetchOnce().catch(error => {
    if (requestCache.activeSources === pending) requestCache.activeSources = undefined;
    throw error;
  });
  requestCache.activeSources = pending;
  return pending;
}

// Resolve only rows already bound to the published edition. A Django overlay
// or client-supplied URL can narrow a proof request, never provide a grant.
// null = unknown authority (retry); an affirmed empty set = exclude all.
export async function servingAuthority(
  env: DiscoverEnv, snapshot: Snapshot, candidates: Card[],
  // Home must combine unknown public results with independent reader
  // exclusions before it can say a sparse recommendation set is exhausted.
  unresolved?: Set<string>,
  requestCache?: DiscoverRequestProofCache,
): Promise<ReadingFilter | null> {
  if (env.DISCOVER_AUTOMATIC_READING !== "true") return () => true;
  try {
    const wanted = new Set(candidates.map(exactUrl).filter(Boolean));
    if (wanted.size > maximum) return null;
    const selected = new Map<string, Item | null>();
    if (requestCache) {
      const byUrl = getSnapshotByUrl(snapshot, requestCache);
      for (const url of wanted) {
        const matched = byUrl.get(url);
        if (matched && matched.length === 1) selected.set(url, matched[0]);
        else if (matched && matched.length > 1) selected.set(url, null);
      }
    } else {
      for (const row of snapshot.items) {
        const url = row.canonical_url;
        if (wanted.has(url)) selected.set(url, selected.has(url) ? null : row);
      }
    }
    const approved = new Set<string>();
    const daily: Item[] = [], imported: Item[] = [], episodes: Item[] = [], pendingArticles: Item[] = [];
    for (const row of selected.values()) {
      if (!row) continue;
      const cacheKey = requestCache ? authorityEvidenceKey(snapshot, row) : "";
      if (requestCache && requestCache.authorityDecisions.has(cacheKey)) {
        if (requestCache.authorityDecisions.get(cacheKey)) approved.add(row.canonical_url);
        continue;
      }
      if (row.content_kind === "podcast_episode") {
        if (chartEpisode(row) && row.daily_feed_key && snapshot.podcast_sources_checked) episodes.push(row);
        else if (requestCache) requestCache.authorityDecisions.set(cacheKey, false);
        continue;
      }
      if (!isAcceptedReading(row) || !canReadLink(row, env)) {
        if (requestCache) requestCache.authorityDecisions.set(cacheKey, false);
        continue;
      }
      if (row.catalog_source_id
        ? !uuid.test(row.id) || !uuid.test(row.catalog_source_id)
        : !row.daily_feed_key || !row.source_slug || !snapshot.daily_run_date) {
        if (requestCache) requestCache.authorityDecisions.set(cacheKey, false);
        continue;
      }
      pendingArticles.push(row);
    }
    if (pendingArticles.length) {
      const matched = await Promise.all(pendingArticles.map(row => matchesCatalogJevEvidence(row, row)));
      for (let idx = 0; idx < pendingArticles.length; idx += 1) {
        const row = pendingArticles[idx];
        if (matched[idx]) {
          (row.catalog_source_id ? imported : daily).push(row);
        } else if (requestCache) {
          requestCache.authorityDecisions.set(authorityEvidenceKey(snapshot, row), false);
        }
      }
    }
    // Intake can advance its raw day before publication catches up. Never
    // substitute the new raw day for old evidence, or let a missing witness
    // make an independently provable work disappear. The checks share no
    // authority: the directory cannot clear an imported row or vice versa.
    const day = snapshot.daily_run_date || "";
    let sharedFacts: Promise<ReadonlySet<string>> | undefined;
    const loadFacts = (): Promise<ReadonlySet<string>> => {
      if (requestCache?.rssOnlyFacts) return requestCache.rssOnlyFacts;
      if (!sharedFacts) {
        const p = rssOnlyOrigins(env.CONTENT_BUCKET).catch(err => {
          if (requestCache && requestCache.rssOnlyFacts === p) requestCache.rssOnlyFacts = undefined;
          sharedFacts = undefined;
          throw err;
        });
        sharedFacts = p;
        if (requestCache) requestCache.rssOnlyFacts = p;
      }
      return sharedFacts;
    };
    type Lane = { items: Item[]; response: Promise<Set<string>> };
    const lanes: Lane[] = [];
    if (imported.length) {
      lanes.push({
        items: imported,
        response: loadFacts().then(facts => revalidateArticles(env, day, imported, undefined, true, requestCache, facts)),
      });
    }
    if (daily.length || episodes.length) {
      const directory = requestActiveReadingSources(env, loadFacts, requestCache);
      if (daily.length) {
        const lane: Lane = { items: daily, response: Promise.all([directory, loadFacts()]).then(([check, facts]) => {
          // A current directory denial is definitive even if the old day’s
          // raw witness is unavailable. Only the remaining rows can be unknown.
          const allowedDaily: Item[] = [];
          for (const item of daily) {
            if (check(item)) allowedDaily.push(item);
            else if (requestCache) requestCache.authorityDecisions.set(authorityEvidenceKey(snapshot, item), false);
          }
          lane.items = allowedDaily;
          return revalidateArticles(env, day, lane.items, check, false, requestCache, facts);
        }) };
        lanes.push(lane);
      }
      if (episodes.length) lanes.push({ items: episodes, response: directory.then(check => new Set(episodes
        .filter(item => check(item)).map(item => item.canonical_url))) });
    }
    let unknown = false;
    const results = await Promise.allSettled(lanes.map(lane => lane.response));
    for (const [position, result] of results.entries()) {
      if (result.status === "rejected") {
        unknown = true;
        // Never cache unknown/failed lane items; keep them retryable.
        if (unresolved) for (const item of lanes[position].items) unresolved.add(item.canonical_url);
      } else {
        for (const item of lanes[position].items) {
          const ok = result.value.has(item.canonical_url);
          if (ok) approved.add(item.canonical_url);
          if (requestCache) requestCache.authorityDecisions.set(authorityEvidenceKey(snapshot, item), ok);
        }
      }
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
export async function wholeWindowAuthority(
  env: DiscoverEnv, snapshot: Snapshot, candidates: Card[], requestCache?: DiscoverRequestProofCache,
) {
  const unresolved = new Set<string>();
  const check = await servingAuthority(env, snapshot, candidates, unresolved, requestCache);
  return unresolved.size ? null : check;
}

export async function bodyAuthority(env: DiscoverEnv, snapshot: Snapshot | null, url: string) {
  if (!snapshot?.items.some(row => row.canonical_url === url && isAcceptedReading(row))) return false;
  const candidate = { canonical_url: url };
  const check = await servingAuthority(env, snapshot, [candidate]);
  return check ? check(candidate) : null;
}
