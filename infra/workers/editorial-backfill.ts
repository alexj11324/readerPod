import type { DiscoverCatalogPgSyncEnv } from "./discover-catalog-sync";
import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";

export interface EditorialBackfillMessage {
  kind: "editorial_backfill";
  runId: string;
  cursor: string;
  step: number;
}

interface Counts {
  scanned: number;
  updated: number;
  with_subtopics: number;
  with_entities: number;
}

interface Receipt extends Counts {
  step: number;
  next_cursor: string;
  status: "pending" | "queued" | "complete";
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const MAX_STEPS = 20_000;
const PATH = "/v1/discover/catalog/editorial-backfill";

async function fetchPage(env: DiscoverCatalogPgSyncEnv, cursor: string) {
  const secret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  const origin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  if (!secret || (!origin && !env.DJANGO_BACKEND)) throw new Error("editorial_backfill_unconfigured");
  // Only the trusted catalog selects rows. Never forward operator data or follow redirects with credentials.
  const init: RequestInit = {
    method: "POST",
    redirect: "manual",
    signal: AbortSignal.timeout(40_000),
    headers: { "Content-Type": "application/json", "X-Worker-Secret": secret },
    body: JSON.stringify({ cursor }),
  };
  let response: Response;
  if (origin) {
    response = await fetch(origin + PATH, init);
  } else {
    const backendBinding = env.DJANGO_BACKEND!;
    const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
    response = await fetchDjangoWithCapacityFallback({
      primaryInstance,
      fallbackInstance,
      makeRequest: () => new Request("https://django.readerpod.internal" + PATH, init),
      getStub: (name) => getDjangoContainerStub(backendBinding, name),
      isTimeoutError: isUpstreamTimeoutError,
    });
  }
  if (!response.ok) throw new Error("editorial_backfill_http_" + response.status);
  const page = (await response.json().catch(() => null)) as
    | (Counts & { next_cursor: string })
    | null;
  if (!page || typeof page.next_cursor !== "string" ||
      (page.next_cursor && (!UUID.test(page.next_cursor) || page.next_cursor <= cursor || !page.scanned)) ||
      !Number.isInteger(page.scanned) || page.scanned < 0 || page.scanned > 250 ||
      [page.updated, page.with_subtopics, page.with_entities].some(
        n => !Number.isInteger(n) || n < 0 || n > page.scanned
      )) throw new Error("editorial_backfill_invalid_response");
  return page;
}

// A per-page conditional claim prevents concurrent deliveries from both updating the same rows.
// The claim expires before the queue's 60s retry and after the bounded backend request.
export async function runEditorialBackfill(env: DiscoverCatalogPgSyncEnv, message: EditorialBackfillMessage) {
  const { runId, cursor, step } = message;
  if (typeof runId !== "string" || !/^[a-zA-Z0-9_-]{1,64}$/.test(runId) ||
      !Number.isInteger(step) || step < 0 || step >= MAX_STEPS ||
      typeof cursor !== "string" || (step === 0 ? cursor !== "" : !UUID.test(cursor))) return;
  const bucket = env.CONTENT_BUCKET;
  const queue = env.IMPORT_QUEUE;
  if (!bucket || !queue) throw new Error("editorial_backfill_unconfigured");
  const prefix = "discover/editorial-backfill/" + runId + "/";
  const key = prefix + step + ".json";
  // Keep the lease, immutable page and delivery receipt separate. Small pages can
  // finish faster than R2's one-write-per-second limit on a single object.
  const done = await (await bucket.get(key))?.json<Receipt>();
  if (done?.status === "queued") return;
  if (done?.status === "complete" && await bucket.get(prefix + "complete.json")) return;
  const pageKey = prefix + step + "-page.json";
  let receipt = done ?? await (await bucket.get(pageKey))?.json<Receipt>();
  if (!receipt) {
    const prior = step ? await (await bucket.get(prefix + (step - 1) + "-page.json"))?.json<Receipt>() : undefined;
    if (step && prior?.next_cursor !== cursor) throw new Error("editorial_backfill_invalid_chain");
    const leaseKey = prefix + step + "-lease.json";
    const lease = await bucket.get(leaseKey);
    if (lease && (!lease.etag || (await lease.json<{ expires: number }>()).expires > Date.now())) {
      throw new Error("editorial_backfill_busy");
    }
    const claim = await bucket.put(leaseKey, JSON.stringify({ expires: Date.now() + 50_000 }), {
      onlyIf: lease ? { etagMatches: lease.etag } : { etagDoesNotMatch: "*" },
    });
    if (!claim) throw new Error("editorial_backfill_busy");
    const page = await fetchPage(env, cursor);
    receipt = {
      step, status: page.next_cursor ? "pending" : "complete", next_cursor: page.next_cursor,
      scanned: (prior?.scanned ?? 0) + page.scanned,
      updated: (prior?.updated ?? 0) + page.updated,
      with_subtopics: (prior?.with_subtopics ?? 0) + page.with_subtopics,
      with_entities: (prior?.with_entities ?? 0) + page.with_entities,
    };
    // Persist only totals and the opaque continuation before dispatch. Outbox retries skip the POST.
    if (!await bucket.put(pageKey, JSON.stringify(receipt), { onlyIf: { etagDoesNotMatch: "*" } })) {
      throw new Error("editorial_backfill_claim_lost");
    }
  }
  if (receipt.status === "complete") {
    if (!done) await bucket.put(key, JSON.stringify(receipt));
    await bucket.put(prefix + "complete.json", JSON.stringify(receipt));
    return;
  }
  if (step + 1 >= MAX_STEPS) throw new Error("editorial_backfill_step_limit");
  await queue.send({
    kind: "editorial_backfill", runId, cursor: receipt.next_cursor, step: step + 1,
  } satisfies EditorialBackfillMessage, { delaySeconds: 3 });
  await bucket.put(key, JSON.stringify({ ...receipt, status: "queued" }));
}
