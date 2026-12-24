import { isEdgeCostKillSwitchActive, type CostGuardEnv } from "./cost-budget-guard";
import { classificationUnavailable, publicationFinished, type DailyReadingJob } from "./daily-reading";
import { dailyDiscoverCollectionState, refreshDiscoverCatalog } from "./discover";
import {
  MANUAL_COLLECTION_QUEUE,
  ManualIdentityUnavailable,
  deterministicManualRunID,
  isManualAdmissionOpen,
  isManualDispatchWellFormed,
  isValidManualDay,
  isValidManualRunId,
  manualOwnerProofRetryDelay,
  sameManualDispatchJob,
  verifyManualPublishIdentity,
  type ManualCollectionConfig,
  type ManualDiscoverDispatchBase,
} from "./manual-discover-identity";
import { invalidateServingActiveReadingSourcesCache, readDailyCatalog } from "./reading-catalog";
import {
  createOnce,
  objectOptions,
  read,
  releaseClaim,
  stamp,
  today,
  tryClaim,
  type DailyEnv,
} from "./reading-store";

const ROOT = "discover/manual-publish/v1/";
const ACTIVE_KEY = ROOT + "active.json";
const MAX_LIFETIME_MS = 2 * 60 * 60_000;
const MAX_CONTINUATION_HOPS = 24;
const CONTINUATION_DELAY_SECONDS = 15;
const LEASE_CONTENTION_DELAY_SECONDS = 60;
const CONTINUATION_EARLY_ABSORB_MS = 5_000;
const WATCHDOG_STALENESS_GRACE_MS = 2 * 60_000;
const COLLECTION_LEASE_SECONDS = 14 * 60;
const STEP_LEASE_SECONDS = 120;

export { MANUAL_COLLECTION_QUEUE, ManualIdentityUnavailable, manualOwnerProofRetryDelay };

type Env = DailyEnv & ManualCollectionConfig & CostGuardEnv;

export interface ManualDiscoverPublishJob extends ManualDiscoverDispatchBase {
  kind: "discover_manual_publish";
}

export type ManualDiscoverPublishMessage = ManualDiscoverPublishJob & { proof?: string };

export type ManualPublishDisabledReason =
  | "cost_kill_switch_active"
  | "manual_collection_disabled"
  | "automatic_reading_disabled"
  | "public_reading_disabled";

export type ManualPublishOutcome =
  | "denied"
  | "expired"
  | "disabled"
  | "already_published"
  | "already_in_progress"
  | "continuing"
  | "verified_empty"
  | "empty_catalog"
  | "dispatched_discover_cycle";

export type ManualPublishReceipt =
  | { status: "already_published"; day: string; run_id: string; completed_at: string }
  | { status: "disabled"; reason: ManualPublishDisabledReason; day: string; run_id: string; completed_at: string }
  | { status: "already_in_progress"; active_run_id: string; day: string; run_id: string; completed_at: string }
  | { status: "verified_empty"; day: string; run_id: string; completed_at: string; hops: number }
  | { status: "empty_catalog"; day: string; run_id: string; completed_at: string; hops: number }
  | { status: "expired"; reason: string; day: string; run_id: string; completed_at: string; hops?: number }
  | {
      status: "dispatched_discover_cycle";
      day: string;
      run_id: string;
      dispatched_at: string;
      catalog_item_count: number;
      hops: number;
    };

type PublishProgress = { hops: number; updated_at: string; scheduled_for?: string };

const same = sameManualDispatchJob<"discover_manual_publish">;
const runKey = (job: Pick<ManualDiscoverPublishJob, "day" | "run_id">) => ROOT + job.day + "/" + job.run_id + "/";
const isPublishResumeOpen = (job: Pick<ManualDiscoverPublishJob, "issued_at">) =>
  Date.now() - Date.parse(job.issued_at) < MAX_LIFETIME_MS;

function disabledSwitchReason(env: Env): ManualPublishDisabledReason | null {
  if (isEdgeCostKillSwitchActive(env)) return "cost_kill_switch_active";
  if (env.DISCOVER_MANUAL_COLLECTION_ENABLED !== "true") return "manual_collection_disabled";
  if (env.DISCOVER_AUTOMATIC_READING !== "true") return "automatic_reading_disabled";
  if (env.DISCOVER_PUBLIC_READING !== "true") return "public_reading_disabled";
  return null;
}

export function observeManualPublishAdmission(
  job: ManualDiscoverPublishJob,
  attempt: number,
  outcome:
    | "denied"
    | "transient_retry"
    | "retry_window_closed"
    | "retrying_failure"
    | "disabled"
    | "already_published"
    | "already_in_progress"
    | "continuing"
    | "dispatched_discover_cycle"
    | "verified_empty"
    | "empty_catalog"
    | "expired",
) {
  if (!isValidManualRunId(job.run_id) || !isValidManualDay(job.day) ||
      !Number.isSafeInteger(attempt) || attempt < 1) return;
  // Run UUID only correlates this producer receipt; never emit actor/workflow IDs,
  // tokens, upstream data, response headers, exceptions, or credentials.
  console.info("discover_manual_publish_admission", { run: job.run_id, day: job.day, attempt, outcome });
}

async function writeReceiptOnce(env: Env, prefix: string, receipt: ManualPublishReceipt): Promise<ManualPublishReceipt> {
  const key = prefix + "receipt.json";
  const written = await env.CONTENT_BUCKET.put(key, JSON.stringify(receipt), createOnce);
  if (written) return receipt;
  return (await read<ManualPublishReceipt>(env, key)) ?? receipt;
}

async function acquireStepLease(env: Env, key: string): Promise<string> {
  const previous = await env.CONTENT_BUCKET.get(key);
  if (previous && (!previous.etag || (previous.customMetadata?.released !== "true" &&
      Date.now() - previous.uploaded.getTime() < STEP_LEASE_SECONDS * 1000))) {
    throw new Error("manual_publish_step_busy");
  }
  const lease = await env.CONTENT_BUCKET.put(key, crypto.randomUUID(), {
    onlyIf: previous ? { etagMatches: previous.etag } : { etagDoesNotMatch: "*" },
  }) as { etag?: string } | null;
  if (!lease?.etag) throw new Error("manual_publish_step_busy");
  return lease.etag;
}

async function claimActivePublish(
  env: Env,
  job: ManualDiscoverPublishJob,
): Promise<{ claimed: true } | { claimed: false; activeRunId: string }> {
  const prior = await env.CONTENT_BUCKET.get(ACTIVE_KEY);
  const priorOwner = await prior?.json<ManualDiscoverPublishJob>().catch(() => undefined);
  if (priorOwner?.run_id === job.run_id) {
    if (!same(priorOwner, job)) throw new Error("manual_publish_active_mismatch");
    return { claimed: true };
  }
  if (prior) {
    if (!prior.etag) throw new Error("manual_publish_active_unbound");
    if (priorOwner && isManualDispatchWellFormed(priorOwner, "discover_manual_publish") &&
        priorOwner.day === job.day && isPublishResumeOpen(priorOwner)) {
      const priorReceipt = await read<ManualPublishReceipt>(env, runKey(priorOwner) + "receipt.json");
      const priorTerminated =
        priorReceipt &&
        (priorReceipt.status !== "dispatched_discover_cycle" || await publicationFinished(env, priorOwner.day));
      if (!priorTerminated) {
        return { claimed: false, activeRunId: priorOwner.run_id };
      }
    }
  }
  const put = await env.CONTENT_BUCKET.put(ACTIVE_KEY, JSON.stringify(job), {
    ...objectOptions,
    onlyIf: prior ? { etagMatches: prior.etag } : { etagDoesNotMatch: "*" },
  });
  if (!put) throw new Error("manual_publish_active_race");
  return { claimed: true };
}

// Called only from the existing private Queue consumer (`readerpod-import-jobs`).
// Never exposed over HTTP. Drives the real daily Discover pipeline (catalog
// refresh -> Jev selection -> free extraction + lawful Firecrawl recovery ->
// live `discover/publication/v1/current.json`) immediately on owner demand
// without waiting for the 05:00 UTC scheduled tick.
export async function runManualDiscoverPublish(
  env: Env,
  input: ManualDiscoverPublishMessage,
  ctx?: ExecutionContext,
): Promise<ManualPublishOutcome> {
  if (!env.CONTENT_BUCKET || !env.IMPORT_QUEUE) return "denied";
  const { proof, ...job } = input;
  if (!isManualDispatchWellFormed(job, "discover_manual_publish")) return "denied";

  const bucket = env.CONTENT_BUCKET;
  const prefix = runKey(job);
  const bound = await read<ManualDiscoverPublishJob>(env, prefix + "request.json");
  if (bound && !same(bound, job)) return "denied";

  if (bound) {
    const existingReceipt = await read<ManualPublishReceipt>(env, prefix + "receipt.json");
    if (existingReceipt) return existingReceipt.status;
  }

  if (!bound) {
    if (job.day !== today() || !isManualAdmissionOpen(job) ||
        await deterministicManualRunID(job.workflow_run_id) !== job.run_id ||
        !await verifyManualPublishIdentity(job, proof)) {
      return "denied";
    }
    if (!await bucket.put(prefix + "request.json", JSON.stringify(job), createOnce)) {
      const winning = await read<ManualDiscoverPublishJob>(env, prefix + "request.json");
      if (!winning || !same(winning, job)) return "denied";
    }
  } else if (job.day !== today() || !isPublishResumeOpen(job)) {
    const progress = await read<PublishProgress>(env, prefix + "progress.json");
    const saved = await writeReceiptOnce(env, prefix, {
      status: "expired",
      reason: job.day !== today() ? "utc_day_rolled_over" : "max_lifetime_exceeded",
      day: job.day,
      run_id: job.run_id,
      completed_at: stamp(),
      ...(progress ? { hops: progress.hops } : {}),
    });
    return saved.status;
  }

  const disabledReason = disabledSwitchReason(env);
  if (disabledReason) {
    const saved = await writeReceiptOnce(env, prefix, {
      status: "disabled",
      reason: disabledReason,
      day: job.day,
      run_id: job.run_id,
      completed_at: stamp(),
    });
    return saved.status;
  }

  if (await publicationFinished(env, job.day)) {
    const saved = await writeReceiptOnce(env, prefix, {
      status: "already_published",
      day: job.day,
      run_id: job.run_id,
      completed_at: stamp(),
    });
    return saved.status;
  }

  const activeClaim = await claimActivePublish(env, job);
  if (!activeClaim.claimed) {
    const saved = await writeReceiptOnce(env, prefix, {
      status: "already_in_progress",
      active_run_id: activeClaim.activeRunId,
      day: job.day,
      run_id: job.run_id,
      completed_at: stamp(),
    });
    return saved.status;
  }

  const stepLeaseKey = prefix + "lease";
  const stepLeaseEtag = await acquireStepLease(env, stepLeaseKey);
  try {
    const existingReceipt = await read<ManualPublishReceipt>(env, prefix + "receipt.json");
    if (existingReceipt) return existingReceipt.status;

    if (await publicationFinished(env, job.day)) {
      const saved = await writeReceiptOnce(env, prefix, {
        status: "already_published",
        day: job.day,
        run_id: job.run_id,
        completed_at: stamp(),
      });
      return saved.status;
    }

    const progressKey = prefix + "progress.json";
    const storedProgress = await bucket.get(progressKey);
    let progressEtag = storedProgress?.etag;
    const previousProgress = await storedProgress?.json<PublishProgress>().catch(() => undefined);
    const scheduledForMs = previousProgress?.scheduled_for ? Date.parse(previousProgress.scheduled_for) : Number.NaN;
    if (Number.isFinite(scheduledForMs) && scheduledForMs - Date.now() > CONTINUATION_EARLY_ABSORB_MS) {
      // Absorb early watchdog overlaps and Cloudflare Queues at-least-once duplicates
      // while a delayed continuation is already durably scheduled in the future.
      return "continuing";
    }
    const currentHops = previousProgress?.hops ?? 0;
    const nextHop = currentHops + 1;
    if (nextHop > MAX_CONTINUATION_HOPS) {
      const saved = await writeReceiptOnce(env, prefix, {
        status: "expired",
        reason: "max_hops_exceeded",
        day: job.day,
        run_id: job.run_id,
        completed_at: stamp(),
        hops: currentHops,
      });
      return saved.status;
    }

    const writeProgress = async (next: PublishProgress) => {
      const wrote = await bucket.put(progressKey, JSON.stringify(next), {
        ...objectOptions,
        onlyIf: progressEtag ? { etagMatches: progressEtag } : { etagDoesNotMatch: "*" },
      }) as { etag?: string } | null;
      if (!wrote) throw new Error("manual_publish_progress_race");
      progressEtag = wrote.etag;
    };

    const scheduleContinuation = async (delaySeconds: number): Promise<ManualPublishOutcome> => {
      if (job.day !== today() || !isPublishResumeOpen(job)) {
        const saved = await writeReceiptOnce(env, prefix, {
          status: "expired",
          reason: job.day !== today() ? "utc_day_rolled_over" : "max_lifetime_exceeded",
          day: job.day,
          run_id: job.run_id,
          completed_at: stamp(),
          hops: currentHops,
        });
        return saved.status;
      }
      await env.IMPORT_QUEUE.send(job, { delaySeconds });
      // Persist hops + scheduled_for ONLY after IMPORT_QUEUE.send succeeds while
      // still holding stepLease so failed sends retry immediately without burning hops.
      const scheduledFor = new Date(Date.now() + delaySeconds * 1000).toISOString();
      await writeProgress({ hops: nextHop, updated_at: stamp(), scheduled_for: scheduledFor });
      return "continuing";
    };

    invalidateServingActiveReadingSourcesCache(env);

    const collection = await dailyDiscoverCollectionState(env, job.day);
    if (collection === "verified_empty") {
      const saved = await writeReceiptOnce(env, prefix, {
        status: "verified_empty",
        day: job.day,
        run_id: job.run_id,
        completed_at: stamp(),
        hops: nextHop,
      });
      return saved.status;
    }

    const due = collection === "due";
    const current = due
      ? null
      : await readDailyCatalog(env, job.day).catch((error: Error) => {
          if (error.message !== "reading_catalog_not_current") throw error;
          return null;
        });

    let catalogItemCount = current?.items.length ?? 0;
    if (!current || classificationUnavailable(current)) {
      const collectionLease = await tryClaim(env, job.day, "collection", COLLECTION_LEASE_SECONDS);
      if (!collectionLease) {
        return scheduleContinuation(LEASE_CONTENTION_DELAY_SECONDS);
      }

      let collectionReleased = false;
      const releaseCollectionStrict = async () => {
        if (collectionReleased) return;
        await releaseClaim(bucket, collectionLease);
        collectionReleased = true;
      };
      const releaseCollectionBestEffort = async () => {
        if (collectionReleased) return;
        try {
          await releaseClaim(bucket, collectionLease);
          collectionReleased = true;
        } catch {
          // Best-effort cleanup while unwinding an existing error; never mask the root cause.
        }
      };

      try {
        const catalog = await refreshDiscoverCatalog(env, ctx, undefined, {
          dailyRunDate: job.day,
          skipYieldCycleEnqueue: true,
        });
        if (catalog.collection_continuation_pending) {
          // Release the shared `collection` lease strictly BEFORE scheduling/recording
          // the next hop. Propagate any R2 release error so queue retry recovers instead
          // of silently stranding an unreleased 14-minute lease.
          await releaseCollectionStrict();
          return scheduleContinuation(CONTINUATION_DELAY_SECONDS);
        }
        await releaseCollectionStrict();

        if (catalog.collection_verified_empty && await dailyDiscoverCollectionState(env, job.day) === "verified_empty") {
          const saved = await writeReceiptOnce(env, prefix, {
            status: "verified_empty",
            day: job.day,
            run_id: job.run_id,
            completed_at: stamp(),
            hops: nextHop,
          });
          return saved.status;
        }
        if (!catalog.items.length) {
          const saved = await writeReceiptOnce(env, prefix, {
            status: "empty_catalog",
            day: job.day,
            run_id: job.run_id,
            completed_at: stamp(),
            hops: nextHop,
          });
          return saved.status;
        }
        if (classificationUnavailable(catalog)) {
          throw new Error("daily_classifier_unavailable");
        }
        catalogItemCount = catalog.items.length;
      } finally {
        await releaseCollectionBestEffort();
      }
    }

    if (job.day !== today() || !isPublishResumeOpen(job)) {
      const saved = await writeReceiptOnce(env, prefix, {
        status: "expired",
        reason: job.day !== today() ? "utc_day_rolled_over" : "max_lifetime_exceeded",
        day: job.day,
        run_id: job.run_id,
        completed_at: stamp(),
        hops: nextHop,
      });
      return saved.status;
    }

    if (await publicationFinished(env, job.day)) {
      const saved = await writeReceiptOnce(env, prefix, {
        status: "already_published",
        day: job.day,
        run_id: job.run_id,
        completed_at: stamp(),
      });
      return saved.status;
    }

    await env.IMPORT_QUEUE.send({ kind: "discover_cycle", day: job.day } satisfies DailyReadingJob);
    const saved = await writeReceiptOnce(env, prefix, {
      status: "dispatched_discover_cycle",
      day: job.day,
      run_id: job.run_id,
      dispatched_at: stamp(),
      catalog_item_count: catalogItemCount,
      hops: nextHop,
    });
    return saved.status;
  } finally {
    await bucket.put(stepLeaseKey, "", {
      onlyIf: { etagMatches: stepLeaseEtag },
      customMetadata: { released: "true", released_from: stepLeaseEtag },
    }).catch(() => undefined);
  }
}

// Watchdog for the existing `*/15 * * * *` cron: if an owner-authorized manual
// full-pipeline run is still active within its 2-hour window BEFORE 05:00 UTC
// (e.g. a delayed acquire retry finished after `fanOut`'s follow-up cycle or a
// Stage-1 continuation message was lost), re-enqueue the exact next step until
// `publicationFinished(env, day)` is true. Yields >= 05:00 UTC watchdog
// ownership exclusively to `scheduleDailyReading`. Never starts a new run.
export async function resumeManualDiscoverPublish(env: Env, at: Date = new Date()): Promise<void> {
  if (!env.CONTENT_BUCKET || !env.IMPORT_QUEUE || disabledSwitchReason(env)) return;
  if (at.getUTCHours() >= 5 || at.toISOString().slice(0, 10) !== today()) return;
  const job = await read<ManualDiscoverPublishJob>(env, ACTIVE_KEY);
  if (!job || !isManualDispatchWellFormed(job, "discover_manual_publish") ||
      job.day !== today() || !isPublishResumeOpen(job)) return;
  const prefix = runKey(job);
  const bound = await read<ManualDiscoverPublishJob>(env, prefix + "request.json");
  if (!bound || !same(bound, job)) return;
  if (await publicationFinished(env, job.day)) return;
  const receipt = await read<ManualPublishReceipt>(env, prefix + "receipt.json");
  if (!receipt) {
    const lease = await env.CONTENT_BUCKET.get(prefix + "lease");
    const leaseActive = Boolean(
      lease &&
      lease.customMetadata?.released !== "true" &&
      at.getTime() - lease.uploaded.getTime() < STEP_LEASE_SECONDS * 1000,
    );
    if (leaseActive) return;
    const progress = await read<PublishProgress>(env, prefix + "progress.json");
    const dueAtMs = Date.parse(progress?.scheduled_for ?? progress?.updated_at ?? job.issued_at);
    if (Number.isFinite(dueAtMs) && at.getTime() < dueAtMs + WATCHDOG_STALENESS_GRACE_MS) {
      return;
    }
    await env.IMPORT_QUEUE.send(job);
  } else if (receipt.status === "dispatched_discover_cycle") {
    await env.IMPORT_QUEUE.send({ kind: "discover_cycle", day: job.day } satisfies DailyReadingJob);
  }
}
