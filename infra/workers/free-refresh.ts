import { refreshDiscoverCatalog, type DiscoverEnv, type DiscoverCatalogSnapshot } from "./discover";
import { isJevConfigured } from "./jev";
import { enqueueDiscoverCatalogPgSync, isDiscoverCatalogPgSyncConfigured } from "./discover-catalog-sync";

export interface FreeRefreshMessage {
  kind: "discover_free_refresh";
}

export interface JevRefreshMessage {
  kind: "discover_jev_refresh";
  scope?: "publisher_feeds" | "publication_indexes";
  retryOf?: string;
}

// Operator-only queue. Never accept URLs, credentials or provider flags from the message.
export async function runFreeRefresh(env: DiscoverEnv, id: string, attempt = 1): Promise<void> {
  return runIsolatedRefresh(env, id, "free", attempt);
}

export async function runJevRefresh(env: DiscoverEnv, id: string, scope?: JevRefreshMessage["scope"], retryOf?: string, attempt = 1): Promise<void> {
  if (scope !== undefined && scope !== "publisher_feeds" && scope !== "publication_indexes") throw new Error("invalid_jev_scope");
  if (retryOf !== undefined && (!scope || typeof retryOf !== "string" || !/^[a-f0-9]{32}$/.test(retryOf))) {
    throw new Error("invalid_retry_parent");
  }
  return runIsolatedRefresh(env, id, "jev", attempt, scope, retryOf);
}

async function runIsolatedRefresh(env: DiscoverEnv, id: string, mode: "free" | "jev", attempt: number, scope?: JevRefreshMessage["scope"], retryOf?: string): Promise<void> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !isDiscoverCatalogPgSyncConfigured(env) || !id) throw new Error(`${mode}_refresh_unconfigured`);
  const prefix = `discover/${mode}-refresh/${encodeURIComponent(id)}`;
  if (await bucket.get(prefix + "/complete.json") || await bucket.get(prefix + "/partial.json")) return;
  const key = prefix + "/snapshot.json";
  const saved = await bucket.get(key);
  // Replay a persisted result without new paid calls, even if the binding has since been removed.
  if (!saved && mode === "jev" && !isJevConfigured(env)) throw new Error("jev_refresh_unconfigured");
  let retrySlugs: Set<string> | undefined;
  if (!saved && retryOf) {
    const parent = await bucket.get(`discover/jev-refresh/${retryOf}/complete.json`);
    const report = await parent?.json<{ failed_sources?: string[] }>();
    if (!Array.isArray(report?.failed_sources) || !report.failed_sources.length) throw new Error("no_failed_sources");
    retrySlugs = new Set(report.failed_sources);
  }
  // Never pass queues, Firecrawl credentials or shared AI Gateway tokens to collection.
  // Jev uses its approved default model/endpoint and the same budget controls as daily discovery.
  const snapshot = saved ? await saved.json<DiscoverCatalogSnapshot>() : await refreshDiscoverCatalog({
    DJANGO_BACKEND: env.DJANGO_BACKEND,
    BACKEND_ORIGIN: env.BACKEND_ORIGIN,
    WORKER_SHARED_SECRET: env.WORKER_SHARED_SECRET,
    INTERNAL_WORKER_SECRET: env.INTERNAL_WORKER_SECRET,
    EXTRACTION_DOMAIN_BLOCKLIST: env.EXTRACTION_DOMAIN_BLOCKLIST,
    EXTRACTION_BLOCKLIST_EXTRA: env.EXTRACTION_BLOCKLIST_EXTRA,
    ...(mode === "jev" ? {
      CONTENT_BUCKET: bucket,
      AI: env.AI,
      TYPESAFE_API_KEY: env.TYPESAFE_API_KEY,
      CF_AIG_GATEWAY_ID: env.CF_AIG_GATEWAY_ID,
      CF_AI_GATEWAY_ID: env.CF_AI_GATEWAY_ID,
      JEV_MONTHLY_BUDGET_USD: env.JEV_MONTHLY_BUDGET_USD,
      COST_KILL_SWITCH: env.COST_KILL_SWITCH,
      EDGE_ACTION_BUDGET_CAP_MICROUSD: env.EDGE_ACTION_BUDGET_CAP_MICROUSD,
    } : {}),
  }, undefined, undefined, {
    isolated: true, enrichCovers: false, publisherFeedsOnly: scope === "publisher_feeds",
    indexedOnly: scope === "publication_indexes", retrySlugs, // Preserve one existing queue attempt for outbox reconciliation before
    // the sixth/final delivery. Terminal partial work is metadata only.
    operatorCapture: { bucket, prefix, allowPartial: attempt >= 5 },
  });
  const partial = (snapshot.operator_pending_sources ?? 0) > 0;
  const routeValid = mode === "free"
    ? snapshot.jev_route_mode === "unconfigured"
    : snapshot.jev_route_mode === "cloudflare_ai_binding" || snapshot.jev_route_mode === "direct";
  // A targeted attempt can legitimately find every endpoint inaccessible. Keep the
  // evidence without retrying permanent failures or claiming a successful import.
  if (!partial && (retryOf || scope === "publication_indexes") && !snapshot.items.length && snapshot.failed_sources.length) {
    await bucket.put(prefix + "/failed.json", JSON.stringify({ ...snapshot, retryOf }));
    return;
  }
  if (!partial && (!snapshot.items.length || !routeValid)) throw new Error(`invalid_${mode}_snapshot`);
  if (!saved) await bucket.put(key, JSON.stringify(snapshot));
  // Selective outboxes avoid replacing the daily ledger. Bound canonical URL lists for Queues.
  const keys: string[] = [];
  for (let i = 0; i < snapshot.items.length; i += 25) {
    const items = snapshot.items.slice(i, i + 25);
    const sync_key = partial ? `free-refresh:operator-partial:${mode}:${id}:${i}` : `${mode}-refresh:${id}:${i}`;
    keys.push(sync_key);
    const marker = prefix + "/queued-" + i + ".json";
    if (await bucket.get(marker)) continue;
    const sent = await enqueueDiscoverCatalogPgSync(env, {
      sync_key, run_date: snapshot.generated_at.slice(0, 10),
      canonical_urls: items.map(item => item.canonical_url),
    }, { capturedItems: items });
    if (!sent) throw new Error(`${mode}_refresh_outbox_failed`);
    await bucket.put(marker, JSON.stringify({ sync_key }));
  }
  const { items, ...stats } = snapshot;
  if (partial) {
    await bucket.put(prefix + "/partial.json", JSON.stringify({
      reason: "source_continuation_remaining", pending_sources: snapshot.operator_pending_sources,
      ...(snapshot.operator_incomplete_sources ? { incomplete_sources: snapshot.operator_incomplete_sources } : {}),
      metadata_handed_off: items.length, keys, paid_review: "not_attempted",
    }));
    return;
  }
  await bucket.put(prefix + "/complete.json", JSON.stringify({
    ...stats, retryOf, tagged: items.filter(item => item.topics.length).length, keys,
  }));
}
