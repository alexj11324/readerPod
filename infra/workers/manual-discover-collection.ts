import { ManualIdentityUnavailable, verifyManualDiscoverIdentity } from "./manual-discover-identity";
import type { IndexCaptureContinuation } from "./publication-index";
import { captureManualDiscoverSource, currentManualDiscoverSources, type DiscoverCatalogArticle } from "./discover";
import { collectManualAuthorStep, currentManualAuthorRefs } from "./daily-author-feeds";
import { catalogItemsFingerprint, enqueueDiscoverCatalogPgSync, readCatalogSyncSuccessRecord } from "./discover-catalog-sync";
import { PUBLISHED_READING_KEY } from "./public-reading";
import { createOnce, objectOptions, read, stamp, type DailyEnv } from "./reading-store";

const ROOT = "discover/manual-collection/v1/";
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const OPERATOR = /^[1-9][0-9]{0,19}$/;
const SHA = /^[0-9a-f]{40}$/;
const LEASE_SECONDS = 120;
const REPOSITORY = "alexj11324/readerpod";
export const MANUAL_COLLECTION_QUEUE = "readerpod-import-jobs";

export interface ManualCollectionConfig {
  DISCOVER_MANUAL_COLLECTION_ENABLED?: string;
}
type Env = DailyEnv & ManualCollectionConfig;
export interface ManualDiscoverCollectionJob {
  kind: "discover_manual_collect";
  run_id: string;
  day: string;
  actor_id: string;
  workflow_run_id: string;
  issued_at: string;
  head_sha: string;
}
export type ManualDiscoverCollectionMessage = ManualDiscoverCollectionJob & { proof?: string };
type Entry = { kind: "source" | "author"; reference: string };
type Plan = { queued_at: string; previous_edition: string | null; entries: Entry[] };
type Settlement = Entry & {
  outcome: "not_attempted" | "failed" | "zero" | "observed" | "unchanged" | "no_eligible_items";
  stage: "admission" | "capture" | "catalog";
};
type Position = {
  cursor: number; offset: number; indexPage?: number; acknowledged: number; observed: number; unsuccessful: number;
  authorsAccepted: number; authorsSkipped: number;
  settlements?: Settlement[];
  pageEvidence?: { observed: boolean; failed: boolean };
  pendingSettlement?: Entry & { stage: "catalog" };
};
type Capture = { outcome: string; verifiedEmpty?: boolean; items: DiscoverCatalogArticle[]; indexContinuation?: IndexCaptureContinuation };
const sourcePageKey = (cursor: number, page: number) => page ? cursor + "-index-" + page : String(cursor);
type StopCheckpoint = {
  kind: "origin_authority_unavailable" | "expired_reconciled";
  run_id: string;
  cursor: number;
  index_page?: number;
  request_etag: string;
  plan_etag: string;
  position_etag: string | null;
  active_etag: string;
  lease_etag: string;
  released_etag?: string;
  held_at: string;
};
const syncKey = (run: string, cursor: string, offset: number) => "free-refresh:manual:" + run + ":" + cursor + ":" + offset;
const ACTIVE_KEY = ROOT + "active.json";
const ADMIT_MS = 15 * 60_000;
const RESUME_MS = 6 * 60 * 60_000;
const admissionOpen = (job: ManualDiscoverCollectionJob) => Date.now() - Date.parse(job.issued_at) < ADMIT_MS;
const resumeOpen = (job: ManualDiscoverCollectionJob) => Date.now() - Date.parse(job.issued_at) < RESUME_MS;
const runKey = (job: ManualDiscoverCollectionJob) => ROOT + job.day + "/" + job.run_id + "/";
const encoder = new TextEncoder();

function same(a: ManualDiscoverCollectionJob, b: ManualDiscoverCollectionJob) {
  return a.run_id === b.run_id && a.actor_id === b.actor_id && a.workflow_run_id === b.workflow_run_id &&
    a.day === b.day && a.issued_at === b.issued_at && a.head_sha === b.head_sha && a.kind === b.kind;
}

async function deterministicRunID(id: string) {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(REPOSITORY + ":" + id))).slice(0, 16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = [...bytes].map(byte => byte.toString(16).padStart(2,"0")).join("");
  return [hex.slice(0,8),hex.slice(8,12),hex.slice(12,16),hex.slice(16,20),hex.slice(20)].join("-");
}

export function observeManualIntakeAdmission(
  job: ManualDiscoverCollectionJob, attempt: number,
  outcome: "denied" | "transient_retry" | "retry_window_closed" | "retrying_failure" | "terminal_checkpoint_pending",
) {
  if (!ID.test(job.run_id) || !/^\d{4}-\d\d-\d\d$/.test(job.day) ||
      !Number.isSafeInteger(attempt) || attempt < 1) return;
  // Run UUID only correlates this producer receipt; do not emit actor/workflow IDs,
  // upstream data, source endpoints, response headers, exceptions or credentials.
  console.info("discover_manual_intake_admission", { run: job.run_id, day: job.day, attempt, outcome });
}

function wellFormed(env: Env, job: ManualDiscoverCollectionJob) {
  return env.DISCOVER_MANUAL_COLLECTION_ENABLED === "true" &&
    job && typeof job === "object" && Object.keys(job).sort().join(",") ===
      "actor_id,day,head_sha,issued_at,kind,run_id,workflow_run_id" &&
    job.kind === "discover_manual_collect" && Object.values(job).every(v => typeof v === "string") &&
    ID.test(job.run_id) && OPERATOR.test(job.actor_id) &&
    OPERATOR.test(job.workflow_run_id) && SHA.test(job.head_sha) &&
    /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(job.issued_at) &&
    job.issued_at.slice(0,10) === job.day && Number.isFinite(Date.parse(job.issued_at)) &&
    Date.parse(job.issued_at) <= Date.now() + 30_000;
}

export { ManualIdentityUnavailable };
export function manualOwnerProofRetryDelay(job: ManualDiscoverCollectionJob, error: ManualIdentityUnavailable) {
  return Math.min(Date.parse(job.issued_at) + ADMIT_MS, error.expiresAt) - Date.now() > 45_000 ? 45 : null;
}

async function acquireLease(env: Env, key: string) {
  const previous = await env.CONTENT_BUCKET.get(key);
  if (previous && (!previous.etag || (previous.customMetadata?.released !== "true" &&
      Date.now() - previous.uploaded.getTime() < LEASE_SECONDS * 1000))) throw new Error("manual_step_busy");
  const lease = await env.CONTENT_BUCKET.put(key, crypto.randomUUID(), {
    onlyIf: previous ? { etagMatches: previous.etag } : { etagDoesNotMatch: "*" },
  }) as { etag?: string } | null;
  if (!lease?.etag) throw new Error("manual_step_busy");
  return lease.etag;
}

async function cleanOriginBoundary(env: Env, prefix: string, cursor: number, page = 0, entry?: Entry) {
  const key = sourcePageKey(cursor, page);
  const [capture, submitted, author, staged] = await Promise.all([
    env.CONTENT_BUCKET.get(prefix + "capture-" + key + ".json"),
    env.CONTENT_BUCKET.list({ prefix: prefix + "sent-" + key + "-", limit: 1 }),
    entry?.kind === "author" ? env.CONTENT_BUCKET.get(prefix + "author-checkpoint/" + entry.reference) : null,
    entry?.kind === "author" ? env.CONTENT_BUCKET.list({ prefix: prefix + "author-input/" + entry.reference + "/", limit: 1 }) : null,
  ]);
  return !capture && !submitted.truncated && !submitted.objects.length &&
    !author && (!staged || (!staged.truncated && !staged.objects.length));
}

async function reconciledExpiredBoundary(env: Env, owner: ManualDiscoverCollectionJob, plan: Plan, view?: Position) {
  if (resumeOpen(owner) || !Array.isArray(plan.entries)) return false;
  const {cursor, offset, indexPage: page = 0} = view ?? {cursor: 0, offset: 0};
  if (!Number.isSafeInteger(cursor) || cursor < 0 || cursor > plan.entries.length ||
      !Number.isSafeInteger(offset) || offset < 0 || offset % 25 !== 0 || !Number.isSafeInteger(page) || page < 0) return false;
  const prefix = runKey(owner), entry = plan.entries[cursor];
  const pageKey = sourcePageKey(cursor, page);
  if (entry && (!/^[0-9a-f]{64}$/.test(entry.reference) || !["source","author"].includes(entry.kind))) return false;
  if (!entry || entry.kind !== "source") return !offset && !page && cleanOriginBoundary(env, prefix, cursor, 0, entry);
  // A nonzero page must descend from the exact previous captured continuation.
  if (page > 0) {
    const previous = await read<Capture>(env, prefix + "capture-" + sourcePageKey(cursor, page - 1) + ".json");
    if (!previous?.indexContinuation?.pending.length) return false;
  }
  const capture = await read<Capture>(env, prefix + "capture-" + pageKey + ".json");
  if (!capture) return !offset && cleanOriginBoundary(env, prefix, cursor, page, entry);
  if (!Array.isArray(capture.items) || offset > capture.items.length) return false;
  if (!capture.items.length) {
    const sent = await env.CONTENT_BUCKET.list({ prefix: prefix + "sent-" + pageKey + "-", limit: 1 });
    return offset === 0 && !sent.truncated && !sent.objects.length;
  }
  // Previously advanced offsets already carry durable D acknowledgement.
  // Bound this proof's storage reads; a too-large/partial lane stays held.
  const maximumRecoveryPages = 16;
  if (Math.ceil((capture.items.length - offset) / 25) > maximumRecoveryPages) return false;
  for (let at = offset; at < capture.items.length; at += 25) {
    const acknowledged = await readCatalogSyncSuccessRecord(env, syncKey(owner.run_id, pageKey, at));
    const expected = capture.items.slice(at, at + 25);
    if (acknowledged?.run_date !== owner.day || acknowledged.item_count !== expected.length ||
        acknowledged.items_fingerprint !== await catalogItemsFingerprint(expected)) return false;
  }
  return true;
}

async function readStopBoundary(env: Env, owner: ManualDiscoverCollectionJob) {
  const prefix = runKey(owner);
  const [request, plan, position] = await Promise.all([
    env.CONTENT_BUCKET.get(prefix + "request.json"), env.CONTENT_BUCKET.get(prefix + "plan.json"),
    env.CONTENT_BUCKET.get(prefix + "position.json"),
  ]);
  const bound = await request?.json<ManualDiscoverCollectionJob>();
  const planValue = await plan?.json<Plan>();
  const view = await position?.json<Position>();
  if (!bound || !same(bound, owner) || !request?.etag || !plan?.etag || !Array.isArray(planValue?.entries) ||
      (position && (!position.etag || !view))) return undefined;
  return { requestEtag: request.etag, planEtag: plan.etag, position, planValue, view, cursor: view?.cursor ?? 0 };
}

async function terminalOriginHoldReleased(env: Env, owner: ManualDiscoverCollectionJob, activeEtag: string,
  hold: R2ObjectBody, lease: R2ObjectBody | null) {
  const saved = await hold.json<StopCheckpoint>();
  if (!saved || !["origin_authority_unavailable", "expired_reconciled"].includes(saved.kind) ||
      saved.run_id !== owner.run_id || saved.active_etag !== activeEtag ||
      !Number.isSafeInteger(saved.cursor) || saved.cursor < 0 || !lease ||
      lease.customMetadata?.released !== "true" || lease.customMetadata?.released_from !== saved.lease_etag) return false;
  const current = await readStopBoundary(env, owner);
  if (!current || current.requestEtag !== saved.request_etag || current.planEtag !== saved.plan_etag ||
      (current.position?.etag ?? null) !== saved.position_etag || current.cursor !== saved.cursor ||
      (saved.index_page ?? 0) !== (current.view?.indexPage ?? 0)) return false;
  if (saved.kind === "expired_reconciled") return lease.etag === saved.released_etag &&
    reconciledExpiredBoundary(env, owner, current.planValue, current.view);
  return (current.view?.offset ?? 0) === 0 && cleanOriginBoundary(env, runKey(owner), saved.cursor, saved.index_page ?? 0,
    current.planValue.entries[saved.cursor]);
}

async function sealExpiredManualScope(env: Env, owner: ManualDiscoverCollectionJob, activeEtag: string, lease: R2ObjectBody | null) {
  if (resumeOpen(owner) || !lease?.etag || lease.customMetadata?.released !== "true" ||
      !lease.customMetadata.released_from) return false;
  const checkpoint = await readStopBoundary(env, owner);
  if (!checkpoint || !await reconciledExpiredBoundary(env, owner, checkpoint.planValue, checkpoint.view)) return false;
  const key = runKey(owner) + "hold.json";
  const stopped: StopCheckpoint = {
    kind: "expired_reconciled", run_id: owner.run_id, active_etag: activeEtag,
    cursor: checkpoint.cursor,
    ...(checkpoint.view?.indexPage ? { index_page: checkpoint.view.indexPage } : {}),
    lease_etag: lease.customMetadata.released_from, released_etag: lease.etag,
    request_etag: checkpoint.requestEtag, plan_etag: checkpoint.planEtag,
    position_etag: checkpoint.position?.etag ?? null, held_at: stamp(),
  };
  await env.CONTENT_BUCKET.put(key, JSON.stringify(stopped), createOnce);
  const [marker, liveLease] = await Promise.all([env.CONTENT_BUCKET.get(key), env.CONTENT_BUCKET.get(runKey(owner) + "lease")]);
  return !!marker && terminalOriginHoldReleased(env, owner, activeEtag, marker, liveLease);
}

async function completedManualScope(env: Env, owner: ManualDiscoverCollectionJob, receipt: R2ObjectBody) {
  const prefix = runKey(owner);
  const [bound, plan, done, position] = await Promise.all([
    read<ManualDiscoverCollectionJob>(env, prefix + "request.json"),
    read<Plan>(env, prefix + "plan.json"),
    receipt.json<Position & Record<string, unknown>>(),
    env.CONTENT_BUCKET.get(prefix + "position.json"),
  ]);
  const terminal = await position?.json<Position>();
  const counters = (["cursor", "offset", "acknowledged", "observed", "unsuccessful", "authorsAccepted", "authorsSkipped"] as const);
  const edition = (value: unknown) => value === null ||
    (typeof value === "string" && !!value.trim() && value.length <= 128);
  const timestamp = (value: unknown) => typeof value === "string" ? Date.parse(value) : Number.NaN;
  return !!bound && same(bound, owner) && Array.isArray(plan?.entries) && !!done &&
    counters.every(key => Number.isSafeInteger(done[key]) && done[key] >= 0) &&
    (plan.entries.length === 0
      ? !position && done.position_etag === null && counters.every(key => done[key] === 0)
      : !!position?.etag && done.position_etag === position.etag && !!terminal && counters.every(key => done[key] === terminal[key])) &&
    done.cursor === plan.entries.length && done.indexPage === undefined && terminal?.indexPage === undefined &&
    done.offset === 0 && done.acknowledged === done.observed &&
    edition(done.previous_edition) && edition(done.current_edition) && done.previous_edition === plan.previous_edition &&
    done.prepared_at === plan.queued_at && timestamp(done.completed_at) >= timestamp(done.prepared_at) &&
    done.catalog_metadata_only === true && done.qualification === "normal_pool_only" && done.paid_review === "not_requested" &&
    done.paid_dispatches === 0 && done.published_by_this_run === false;
}

async function claimActive(env: Env, job: ManualDiscoverCollectionJob) {
  const prior = await env.CONTENT_BUCKET.get(ACTIVE_KEY);
  const owner = await prior?.json<ManualDiscoverCollectionJob>();
  if (owner?.run_id === job.run_id) return same(owner, job) && resumeOpen(job);
  if (!admissionOpen(job)) return false;
  if (prior) {
    if (!prior.etag || !owner || !wellFormed(env, owner)) throw new Error("manual_active_unbound");
    const priorComplete = await env.CONTENT_BUCKET.get(runKey(owner) + "complete.json");
    if (priorComplete && !await completedManualScope(env, owner, priorComplete)) {
      throw new Error("manual_terminal_checkpoint_unverified");
    }
    if (!priorComplete) {
      const ownerPrefix = runKey(owner);
      const [lease, hold] = await Promise.all([
        env.CONTENT_BUCKET.get(ownerPrefix + "lease"), env.CONTENT_BUCKET.get(ownerPrefix + "hold.json"),
      ]);
      const workInFlight = lease && lease.customMetadata?.released !== "true" &&
        Date.now() - lease.uploaded.getTime() < LEASE_SECONDS * 1000;
      if (hold) {
        if (!await terminalOriginHoldReleased(env, owner, prior.etag, hold, lease)) {
          throw new Error("manual_terminal_checkpoint_unverified");
        }
      } else {
        if (resumeOpen(owner) || workInFlight) throw new Error("manual_day_already_running");
        // A freshly authorized owner may certify a released, reconciled old
        // boundary, never infer one from old timestamps or re-run its work.
        if (!await sealExpiredManualScope(env, owner, prior.etag, lease)) {
          throw new Error("manual_terminal_checkpoint_unverified");
        }
      }
    }
  }
  return !!await env.CONTENT_BUCKET.put(ACTIVE_KEY, JSON.stringify(job), {
    ...objectOptions, onlyIf: prior ? { etagMatches: prior.etag } : { etagDoesNotMatch: "*" },
  });
}

class ManualOriginAuthorityDenied extends Error {}

async function authorizeFreshOrigin(env: Env, job: ManualDiscoverCollectionJob) {
  const active = await read<ManualDiscoverCollectionJob>(env, ACTIVE_KEY);
  if (!active || !same(active, job) || !resumeOpen(job)) throw new ManualOriginAuthorityDenied();
}

async function planCollection(env: Env, key: string): Promise<Plan> {
  const existing = await read<Plan>(env, key);
  if (existing) return existing;
  const [sources, authors, edition] = await Promise.all([
    currentManualDiscoverSources(env), currentManualAuthorRefs(env), env.CONTENT_BUCKET.get(PUBLISHED_READING_KEY),
  ]);
  const entries: Entry[] = [
    ...sources.map(({ reference }) => ({ kind: "source" as const, reference })),
    ...authors.map(reference => ({ kind: "author" as const, reference })),
  ];
  const unique = [...new Map(entries.map(entry => [entry.kind + ":" + entry.reference, entry])).values()];
  const plan = { queued_at: stamp(), previous_edition: edition?.etag ?? null, entries: unique };
  if (!await env.CONTENT_BUCKET.put(key, JSON.stringify(plan), createOnce)) throw new Error("manual_plan_race");
  return plan;
}

// Called only from the existing private Queue consumer or repair wake. HTTP
// requests, including a Discover refresh, never call this entrypoint.
export async function runManualDiscoverCollection(env: Env, input: ManualDiscoverCollectionMessage, attempt = 1) {
  const { proof, ...job } = input;
  if (!wellFormed(env, job)) return "denied";
  const bucket = env.CONTENT_BUCKET;
  const prefix = runKey(job);
  const bound = await read<ManualDiscoverCollectionJob>(env, prefix + "request.json");
  const active = await read<ManualDiscoverCollectionJob>(env, ACTIVE_KEY);
  if (bound && !same(bound, job)) return "denied";
  if (bound) {
    const receipt = await bucket.get(prefix + "complete.json");
    if (receipt) {
      if (!await completedManualScope(env, job, receipt)) throw new Error("manual_terminal_checkpoint_unverified");
      return "complete";
    }
  }
  if (bound && await bucket.get(prefix + "hold.json")) return "denied";
  if (!resumeOpen(job)) return "expired";
  // The only record allowed to repair a lost write of request.json is the
  // exact singleton owner CAS. Past partitions are never moved or renewed.
  if (!(active && same(active, job)) && (bound || !admissionOpen(job) ||
      await deterministicRunID(job.workflow_run_id) !== job.run_id || !await verifyManualDiscoverIdentity(job, proof))) return "denied";
  if (!await claimActive(env, job)) return "denied";
  if (!bound && !await bucket.put(prefix + "request.json", JSON.stringify(job), createOnce)) {
    const winning = await read<ManualDiscoverCollectionJob>(env, prefix + "request.json");
    if (!winning || !same(winning, job)) return "denied";
  }
  const leaseKey = prefix + "lease";
  const lease = await acquireLease(env, leaseKey);
  try {
    const global = await read<ManualDiscoverCollectionJob>(env, ACTIVE_KEY);
    if (!global || !same(global, job) || await bucket.get(prefix + "hold.json")) return "denied";
    if (!resumeOpen(job)) return "expired";
    const plan = await planCollection(env, prefix + "plan.json");
    const location = prefix + "position.json";
    const stored = await bucket.get(location);
    if (stored && !stored.etag) throw new Error("manual_position_unbound");
    const position = await stored?.json<Position>() ??
      { cursor: 0, offset: 0, acknowledged: 0, observed: 0, unsuccessful: 0, authorsAccepted: 0, authorsSkipped: 0, settlements: [] };
    if (!Number.isSafeInteger(position.cursor) || position.cursor < 0 || position.cursor > plan.entries.length ||
        !Number.isSafeInteger(position.offset) || position.offset < 0) throw new Error("invalid_manual_position");
    const page = position.indexPage ?? 0;
    if (!Number.isSafeInteger(page) || page < 0) throw new Error("invalid_manual_position");
    const entry = plan.entries[position.cursor];
    if (!entry) {
      const edition = await bucket.get(PUBLISHED_READING_KEY);
      if (!resumeOpen(job)) return "expired";
      await bucket.put(prefix + "complete.json", JSON.stringify({
        ...position, position_etag: stored?.etag ?? null, prepared_at: plan.queued_at, completed_at: stamp(),
        catalog_metadata_only: true, qualification: "normal_pool_only", paid_review: "not_requested",
        paid_dispatches: 0, published_by_this_run: false,
        previous_edition: plan.previous_edition, current_edition: edition?.etag ?? null,
      }), createOnce);
      return "complete";
    }
    if (!resumeOpen(job)) return "expired";
    const checkpoint = async (next: Position) => {
      if (!await bucket.put(location, JSON.stringify(next), {
        ...objectOptions, onlyIf: stored ? { etagMatches: stored.etag } : { etagDoesNotMatch: "*" },
      })) throw new Error("manual_position_race");
    };
    const record = (outcome: Settlement["outcome"], stage: Settlement["stage"]) =>
      position.settlements?.push({ ...entry, outcome, stage });
    let continuationDelay = 2;
    if (entry.kind === "author") {
      const result = await collectManualAuthorStep(env, job.day, entry.reference, prefix, attempt,
        () => resumeOpen(job), () => authorizeFreshOrigin(env, job));
      if (result !== "continue") {
        const outcome = result.outcome;
        if (outcome === "origin_cooldown" || outcome === "not_attempted") record("not_attempted", "admission");
        else if (outcome === "catalog_rejected") record("failed", "catalog");
        else if (outcome === "unchanged") record("unchanged", "capture");
        else if (outcome === "verified_empty_feed") record("zero", "capture");
        else if (outcome === "no_recent_items") record("no_eligible_items", "capture");
        else if (outcome === "processed") record("observed", "catalog");
        else record("failed", "capture");
        position.cursor++;
        position.authorsAccepted += result.accepted ?? 0;
        position.authorsSkipped += result.skipped ?? 0;
        if (!["processed","unchanged","no_recent_items","verified_empty_feed"].includes(result.outcome)) position.unsuccessful++;
      }
    } else {
      const pageKey = sourcePageKey(position.cursor, page);
      const captureKey = prefix + "capture-" + pageKey + ".json";
      let capture = await read<Capture>(env, captureKey);
      if (!capture) {
        const previous = page > 0
          ? await read<Capture>(env, prefix + "capture-" + sourcePageKey(position.cursor, page - 1) + ".json") : null;
        if (page > 0 && !previous?.indexContinuation?.pending.length) throw new Error("invalid_manual_capture");
        capture = await captureManualDiscoverSource(env, entry.reference, () => authorizeFreshOrigin(env, job),
          previous?.indexContinuation);
        if (!resumeOpen(job)) return "expired";
        if (!await bucket.put(captureKey, JSON.stringify(capture), createOnce)) throw new Error("manual_capture_race");
      }
      if (!Array.isArray(capture.items) || position.offset > capture.items.length) throw new Error("invalid_manual_capture");
      const before = { ...position };
      if (position.offset === 0) position.observed += capture.items.length;
      const batch = capture.items.slice(position.offset, position.offset + 25);
      if (batch.length) {
        const key = syncKey(job.run_id, pageKey, position.offset);
        const completed = await readCatalogSyncSuccessRecord(env, key);
        if (!completed) {
          if (position.settlements && !before.pendingSettlement) {
            if (!resumeOpen(job)) return "expired";
            await checkpoint({ ...before, pendingSettlement: { ...entry, stage: "catalog" } });
          }
          const sentKey = prefix + "sent-" + pageKey + "-" + position.offset;
          if (!await bucket.get(sentKey)) {
            const sent = await enqueueDiscoverCatalogPgSync(env, {
              sync_key: key, run_date: job.day, canonical_urls: batch.map(item => item.canonical_url),
            }, { capturedItems: batch });
            if (!sent) throw new Error("manual_metadata_queue_unavailable");
            await bucket.put(sentKey, "{}", createOnce);
          }
          // Do not move a cursor or count success at producer acknowledgement.
          await env.IMPORT_QUEUE.send(job, { delaySeconds: 15 });
          return "awaiting_catalog";
        }
        if (completed.run_date !== job.day || completed.item_count !== batch.length ||
            completed.items_fingerprint !== await catalogItemsFingerprint(batch)) throw new Error("manual_catalog_receipt_mismatch");
        delete position.pendingSettlement;
        position.acknowledged += batch.length;
        position.offset += batch.length;
      }
      if (position.offset >= capture.items.length) {
        const evidence = {
          observed: !!position.pageEvidence?.observed || capture.items.length > 0,
          failed: !!position.pageEvidence?.failed || (capture.outcome !== "captured" && capture.outcome !== "source_changed"),
        };
        if (capture.indexContinuation?.pending.length) {
          if (position.settlements) position.pageEvidence = evidence;
          position.indexPage = page + 1;
          if (!capture.items.length) continuationDelay = 45;
        } else {
          if (evidence.failed) record("failed", "capture");
          else if (capture.outcome === "source_changed") {
            record(page === 0 ? "not_attempted" : "failed", page === 0 ? "admission" : "capture");
          } else if (evidence.observed) record("observed", "catalog");
          else if (page === 0 && capture.verifiedEmpty) record("zero", "capture");
          else record("no_eligible_items", "capture");
          if (capture.outcome !== "captured" || evidence.failed) position.unsuccessful++;
          delete position.pageEvidence;
          position.cursor++;
          delete position.indexPage;
        }
        position.offset = 0;
      }
    }
    if (!resumeOpen(job)) return "expired";
    await checkpoint(position);
    await env.IMPORT_QUEUE.send(job, { delaySeconds: continuationDelay });
    return "advanced";
  } catch (error) {
    if (error instanceof ManualOriginAuthorityDenied) return "denied";
    throw error;
  } finally {
    await bucket.put(leaseKey, "", {
      onlyIf: { etagMatches: lease }, customMetadata: { released: "true", released_from: lease },
    }).catch(() => undefined);
  }
}

// Re-enqueue an unfinished trusted request after a lost send, without starting
// a new run or rewinding, refreshing or repartitioning its original cursor.
export async function resumeManualDiscoverCollection(env: Env) {
  if (env.DISCOVER_MANUAL_COLLECTION_ENABLED !== "true") return;
  const job = await read<ManualDiscoverCollectionJob>(env, ACTIVE_KEY);
  if (job && wellFormed(env, job) && resumeOpen(job) && !await env.CONTENT_BUCKET.get(runKey(job) + "complete.json") &&
      !await env.CONTENT_BUCKET.get(runKey(job) + "hold.json")) {
    const bound = await read<ManualDiscoverCollectionJob>(env, runKey(job) + "request.json");
    if (!bound || same(bound, job)) await env.IMPORT_QUEUE.send(job);
  }
}
