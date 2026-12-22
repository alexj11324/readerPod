import { assessCatalogBatch, type DiscoverCatalogArticle, type DiscoverEnv } from "./discover";
import { fetchDiscoverCatalogGetJson, itemPayload, postBatchToDjango } from "./discover-catalog-sync";
import { isJevConfigured } from "./jev";
import { readingDigest, storedArticleDigests } from "./public-reading";

export interface AuthorJevMessage {
  kind: "author_catalog_jev";
  since: string;
  until: string;
  step: number;
}

interface Checkpoint {
  items: DiscoverCatalogArticle[];
  pending: number;
  stopped: boolean;
  error: string | null;
  cost: number;
  requests: number;
}

// One bounded chain per intake window. Only the authenticated catalog chooses
// public items. Never consume article text or provider options from the queue.
export async function runAuthorJev(env: DiscoverEnv, msg: AuthorJevMessage) {
  const { since, until, step } = msg;
  const start = Date.parse(since), end = Date.parse(until);
  if (!Number.isInteger(step) || step < 0 || step >= 2000 ||
      !Number.isFinite(start) || !Number.isFinite(end) || end <= start || end - start > 86400000 ||
      start > Date.now() || new Date(start).toISOString() !== since) return;
  const bucket = env.CONTENT_BUCKET;
  const queue = env.IMPORT_QUEUE;
  if (!bucket || !queue || !isJevConfigured(env)) throw new Error("author_jev_unconfigured");
  const prefix = "discover/author-jev/" + start + "/" + step;
  if (await bucket.get(prefix + ".json")) return;
  const savedKey = prefix + "-decisions.json";
  const saved = await bucket.get(savedKey);
  let batch: Checkpoint;
  if (saved) {
    batch = await saved.json<Checkpoint>();
  } else {
    if (Date.now() >= end) return;
    const page = await fetchDiscoverCatalogGetJson(env, "/catalog/author-pending?since=" +
      encodeURIComponent(since)) as { items: DiscoverCatalogArticle[] } | null;
    if (!Array.isArray(page?.items) || page.items.length > 50) throw new Error("author_jev_catalog_unavailable");
    const settled = await storedArticleDigests(bucket);
    const rows = page.items.filter(item => !settled.has(readingDigest(item.canonical_url)));
    const result = rows.length ? await assessCatalogBatch(env, rows) : null;
    const error = result?.jevLastError || null;
    batch = {
      pending: rows.length, items: rows.filter(item => item.jev_assessed),
      stopped: Boolean(error?.includes("budget_exceeded")), error,
      cost: result?.jevEstimatedCostUsd || 0, requests: result?.jevBatchRequestCount || 0,
    };
    // Preserve decisions across Django timeouts and queue redelivery.
    const written = await bucket.put(savedKey, JSON.stringify(batch), { onlyIf: { etagDoesNotMatch: "*" } });
    if (written === null) throw new Error("author_jev_concurrent_delivery");
  }
  const { items, ...stats } = batch;
  if (items.length) {
    await postBatchToDjango(env, {
      sync_key: "jev-refresh:author:" + start + ":" + step, run_date: since.slice(0, 10),
      sources: [], items: items.map(itemPayload),
    });
  }
  const delaySeconds = items.length === 50 ? 5 : 120;
  const more = !batch.stopped && step < 1999 && Date.now() + delaySeconds * 1000 < end;
  if (more) await queue.send({ kind: msg.kind, since, until, step: step + 1 }, { delaySeconds });
  await bucket.put(prefix + ".json", JSON.stringify({
    ...stats, submitted: items.length, more, completed: new Date().toISOString(),
  }));
  await bucket.delete(savedKey);
}
