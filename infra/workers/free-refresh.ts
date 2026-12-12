import { refreshDiscoverCatalog, type DiscoverEnv, type DiscoverCatalogSnapshot } from "./discover";
import { enqueueDiscoverCatalogPgSync, isDiscoverCatalogPgSyncConfigured } from "./discover-catalog-sync";

export interface FreeRefreshMessage {
  kind: "discover_free_refresh";
}

// Operator-only queue. Never accept URLs, credentials or provider flags from the message.
export async function runFreeRefresh(env: DiscoverEnv, id: string): Promise<void> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket || !isDiscoverCatalogPgSyncConfigured(env) || !id) throw new Error("free_refresh_unconfigured");
  const prefix = "discover/free-refresh/" + encodeURIComponent(id);
  if (await bucket.get(prefix + "/complete.json")) return;
  const key = prefix + "/snapshot.json";
  const saved = await bucket.get(key);
  // Allowlist bindings. No provider keys, queue, bucket or AI binding during collection.
  const snapshot = saved ? await saved.json<DiscoverCatalogSnapshot>() : await refreshDiscoverCatalog({
    DJANGO_BACKEND: env.DJANGO_BACKEND,
    BACKEND_ORIGIN: env.BACKEND_ORIGIN,
    WORKER_SHARED_SECRET: env.WORKER_SHARED_SECRET,
    INTERNAL_WORKER_SECRET: env.INTERNAL_WORKER_SECRET,
    EXTRACTION_DOMAIN_BLOCKLIST: env.EXTRACTION_DOMAIN_BLOCKLIST,
    EXTRACTION_BLOCKLIST_EXTRA: env.EXTRACTION_BLOCKLIST_EXTRA,
  }, undefined, undefined, { isolated: true, enrichCovers: false });
  if (!snapshot.items.length || snapshot.jev_route_mode !== "unconfigured") throw new Error("invalid_free_snapshot");
  if (!saved) await bucket.put(key, JSON.stringify(snapshot));
  // Selective outboxes avoid replacing the daily ledger. Bound canonical URL lists for Queues.
  const keys: string[] = [];
  for (let i = 0; i < snapshot.items.length; i += 25) {
    const items = snapshot.items.slice(i, i + 25);
    const sync_key = "free-refresh:" + id + ":" + i;
    keys.push(sync_key);
    const marker = prefix + "/queued-" + i + ".json";
    if (await bucket.get(marker)) continue;
    const sent = await enqueueDiscoverCatalogPgSync(env, {
      sync_key, run_date: snapshot.generated_at.slice(0, 10),
      canonical_urls: items.map(item => item.canonical_url),
    }, { capturedItems: items });
    if (!sent) throw new Error("free_refresh_outbox_failed");
    await bucket.put(marker, JSON.stringify({ sync_key }));
  }
  const { items, ...stats } = snapshot;
  await bucket.put(prefix + "/complete.json", JSON.stringify({
    ...stats, tagged: items.filter(item => item.topics.length).length, keys,
  }));
}
