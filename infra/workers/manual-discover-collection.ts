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
const WORKFLOW = ".github/workflows/readerpod-manual-discover-collect.yml";
const SUBMIT_STEP = "Verify approved main run and submit one existing-queue request";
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
type Entry = { kind: "source" | "author"; reference: string };
type Plan = { queued_at: string; previous_edition: string | null; entries: Entry[] };
type Position = {
  cursor: number; offset: number; indexPage?: number; acknowledged: number; observed: number; unsuccessful: number;
  authorsAccepted: number; authorsSkipped: number;
};
type Capture = { outcome: string; items: DiscoverCatalogArticle[]; indexContinuation?: IndexCaptureContinuation };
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
const FRESH_ORIGIN_AUTHORITY_MS = 15 * 60_000;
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
  outcome: "denied" | "throttled_retry" | "transient_retry" | "retry_window_closed" | "retrying_failure" | "terminal_origin_hold" | "terminal_checkpoint_pending",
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

export class ManualOwnerProofPending extends Error {
  readonly retryAfter: number;
  readonly retryKind: "transient" | "throttled";
  readonly renewal: boolean;
  constructor(retryAfter: number, retryKind: "transient" | "throttled" = "transient", renewal = false) {
    super("manual_owner_proof_pending");
    this.retryAfter = retryAfter;
    this.retryKind = retryKind;
    this.renewal = renewal;
  }
}

function positiveDeltaSeconds(header: string | null, now: number, asEpoch = false): number | null {
  if (!header) return null;
  const raw = header.trim();
  if (/^[0-9]{1,12}$/.test(raw)) {
    const value = Number(raw);
    return asEpoch ? (value * 1000 > now ? Math.ceil((value * 1000 - now) / 1000) : null) : Math.max(1, value);
  }
  if (asEpoch || !/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} GMT$/.test(raw)) {
    return null;
  }
  const date = Date.parse(raw);
  return Number.isFinite(date) && date > now ? Math.ceil((date - now) / 1000) : null;
}

function confirmOwnerReadStatus(response: Response) {
  const now = Date.now();
  const retryAfter = positiveDeltaSeconds(response.headers.get("Retry-After"), now);
  const rateExhausted = response.headers.get("X-RateLimit-Remaining") === "0";
  // Ordinary forbidden responses remain hard. Never inspect response text.
  const throttled = response.status === 429 || response.status === 403 && (retryAfter !== null || rateExhausted);
  if (throttled) {
    const reset = rateExhausted ? positiveDeltaSeconds(response.headers.get("X-RateLimit-Reset"), now, true) : null;
    throw new ManualOwnerProofPending(Math.max(retryAfter ?? 0, reset ?? 0) || 60, "throttled");
  }
  if (response.status === 404 || response.status === 408 || response.status >= 500 && response.status <= 599) {
    throw new ManualOwnerProofPending(45);
  }
}

export function manualOwnerProofRetryDelay(job: ManualDiscoverCollectionJob, error: ManualOwnerProofPending) {
  const remaining = Math.floor((Date.parse(job.issued_at) + (error.renewal ? RESUME_MS : ADMIT_MS) - Date.now()) / 1000);
  return Number.isFinite(remaining) && error.retryAfter > 0 && error.retryAfter < remaining
    ? error.retryAfter : null;
}

async function confirmProtectedOwnerRun(job: ManualDiscoverCollectionJob, renewal = false) {
  if (!(renewal ? resumeOpen(job) : admissionOpen(job)) ||
      await deterministicRunID(job.workflow_run_id) !== job.run_id) return false;
  // No GitHub credential is sent by the Worker. The production Queue is the
  // platform boundary, and this bounded public read independently checks the
  // exact owner dispatch and approved job, before any storage mutation.
  const url = "https://api.github.com/repos/" + REPOSITORY + "/actions/runs/" + job.workflow_run_id;
  const options: RequestInit = { redirect:"error", credentials:"omit", signal:AbortSignal.timeout(5000),
    headers:{Accept:"application/vnd.github+json", "User-Agent":"ReaderPod/1.0"} };
  const response = await fetch(url, options);
  confirmOwnerReadStatus(response);
  if (!response.ok) return false;
  const run = await response.json() as {
    id: number; head_sha: string; head_branch: string; path: string; event: string; created_at: string; status?: string;
    actor?: {id:number}; triggering_actor?: {id:number}; repository?: {full_name:string;owner:{id:number}};
  };
  if (!run || String(run.id) !== job.workflow_run_id || run.head_sha !== job.head_sha || run.head_branch !== "main" ||
      run.path !== WORKFLOW || run.event !== "workflow_dispatch" || run.created_at !== job.issued_at ||
      run.repository?.full_name?.toLowerCase() !== REPOSITORY ||
      String(run.repository?.owner.id) !== job.actor_id || String(run.actor?.id) !== job.actor_id ||
      String(run.triggering_actor?.id) !== job.actor_id) return false;
  const responseJobs = await fetch(url + "/jobs?per_page=10", {...options, signal:AbortSignal.timeout(5000)});
  confirmOwnerReadStatus(responseJobs);
  if (!responseJobs.ok) return false;
  const listing = await responseJobs.json() as {jobs?: {name:string; steps?: {name:string;status:string;conclusion:string}[]}[]};
  const authorized = listing?.jobs?.some(candidate => candidate.name === "collect" && candidate.steps?.some(step =>
    step.name === SUBMIT_STEP && (step.status === "in_progress" || step.conclusion === "success"))) === true;
  if (!authorized && (run.status === "queued" || run.status === "in_progress" || run.status === "waiting")) {
    throw new ManualOwnerProofPending(45);
  }
  return authorized;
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

class ManualOriginAuthorityDenied extends Error {
  readonly withdrawn: boolean;
  constructor(withdrawn = false) {
    super("manual_origin_authority_denied");
    this.withdrawn = withdrawn;
  }
}

async function authorizeFreshOrigin(env: Env, job: ManualDiscoverCollectionJob, prefix: string) {
  const [active, renewal] = await Promise.all([
    env.CONTENT_BUCKET.get(ACTIVE_KEY), env.CONTENT_BUCKET.get(prefix + "origin-authority.json"),
  ]);
  const current = await active?.json<ManualDiscoverCollectionJob>();
  if (!current || !same(current, job) || !resumeOpen(job)) throw new ManualOriginAuthorityDenied();
  const renewalTimestamp = renewal ? await renewal.json<{verified_at: number}>() : null;
  const authoritativeAt = Math.max(
    active?.uploaded.getTime() ?? 0,
    typeof renewalTimestamp?.verified_at === "number" && renewalTimestamp.verified_at <= Date.now()
      ? renewalTimestamp.verified_at : 0,
  );
  if (Date.now() - authoritativeAt < FRESH_ORIGIN_AUTHORITY_MS) return;
  try {
    if (!await confirmProtectedOwnerRun(job, true)) throw new ManualOriginAuthorityDenied(true);
    if (!resumeOpen(job)) throw new ManualOriginAuthorityDenied();
  } catch (error) {
    if (error instanceof ManualOwnerProofPending) {
      throw new ManualOwnerProofPending(error.retryAfter, error.retryKind, true);
    }
    throw error;
  }
  if (!await env.CONTENT_BUCKET.put(prefix + "origin-authority.json", JSON.stringify({ verified_at: Date.now() }), {
    ...objectOptions, onlyIf: renewal ? { etagMatches: renewal.etag } : { etagDoesNotMatch: "*" },
  })) throw new Error("manual_origin_authority_race");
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
export async function runManualDiscoverCollection(env: Env, job: ManualDiscoverCollectionJob, attempt = 1) {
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
  if (!(active && same(active, job)) && (bound || !await confirmProtectedOwnerRun(job))) return "denied";
  if (!await claimActive(env, job)) return "denied";
  if (!bound && !await bucket.put(prefix + "request.json", JSON.stringify(job), createOnce)) {
    const winning = await read<ManualDiscoverCollectionJob>(env, prefix + "request.json");
    if (!winning || !same(winning, job)) return "denied";
  }
  const leaseKey = prefix + "lease";
  const lease = await acquireLease(env, leaseKey);
  let originBoundary: { cursor: number; page: number; positionEtag: string | null } | undefined;
  try {
    const global = await read<ManualDiscoverCollectionJob>(env, ACTIVE_KEY);
    if (!global || !same(global, job) || await bucket.get(prefix + "hold.json")) return "denied";
    if (!resumeOpen(job)) return "expired";
    const plan = await planCollection(env, prefix + "plan.json");
    const location = prefix + "position.json";
    const stored = await bucket.get(location);
    if (stored && !stored.etag) throw new Error("manual_position_unbound");
    const position = await stored?.json<Position>() ??
      { cursor: 0, offset: 0, acknowledged: 0, observed: 0, unsuccessful: 0, authorsAccepted: 0, authorsSkipped: 0 };
    if (!Number.isSafeInteger(position.cursor) || position.cursor < 0 || position.cursor > plan.entries.length ||
        !Number.isSafeInteger(position.offset) || position.offset < 0) throw new Error("invalid_manual_position");
    const page = position.indexPage ?? 0;
    if (!Number.isSafeInteger(page) || page < 0) throw new Error("invalid_manual_position");
    if (position.offset === 0) originBoundary = { cursor: position.cursor, page, positionEtag: stored?.etag ?? null };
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
    let continuationDelay = 2;
    if (entry.kind === "author") {
      const result = await collectManualAuthorStep(env, job.day, entry.reference, prefix, attempt,
        () => resumeOpen(job), () => authorizeFreshOrigin(env, job, prefix));
      if (result !== "continue") {
        position.cursor++;
        position.authorsAccepted += result.accepted ?? 0;
        position.authorsSkipped += result.skipped ?? 0;
        if (!["processed","unchanged","no_recent_items"].includes(result.outcome)) position.unsuccessful++;
      }
    } else {
      const pageKey = sourcePageKey(position.cursor, page);
      const captureKey = prefix + "capture-" + pageKey + ".json";
      let capture = await read<Capture>(env, captureKey);
      if (!capture) {
        const previous = page > 0
          ? await read<Capture>(env, prefix + "capture-" + sourcePageKey(position.cursor, page - 1) + ".json") : null;
        if (page > 0 && !previous?.indexContinuation?.pending.length) throw new Error("invalid_manual_capture");
        capture = await captureManualDiscoverSource(env, entry.reference, () => authorizeFreshOrigin(env, job, prefix),
          previous?.indexContinuation);
        if (!resumeOpen(job)) return "expired";
        if (!await bucket.put(captureKey, JSON.stringify(capture), createOnce)) throw new Error("manual_capture_race");
      }
      if (!Array.isArray(capture.items) || position.offset > capture.items.length) throw new Error("invalid_manual_capture");
      if (position.offset === 0) position.observed += capture.items.length;
      const batch = capture.items.slice(position.offset, position.offset + 25);
      if (batch.length) {
        const key = syncKey(job.run_id, pageKey, position.offset);
        const completed = await readCatalogSyncSuccessRecord(env, key);
        if (!completed) {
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
        position.acknowledged += batch.length;
        position.offset += batch.length;
      }
      if (position.offset >= capture.items.length) {
        if (capture.indexContinuation?.pending.length) {
          position.indexPage = page + 1;
          if (!capture.items.length) continuationDelay = 45;
        } else {
          if (capture.outcome !== "captured") position.unsuccessful++;
          position.cursor++;
          delete position.indexPage;
        }
        position.offset = 0;
      }
    }
    if (!resumeOpen(job)) return "expired";
    if (!await bucket.put(location, JSON.stringify(position), {
      ...objectOptions, onlyIf: stored ? { etagMatches: stored.etag } : { etagDoesNotMatch: "*" },
    })) throw new Error("manual_position_race");
    await env.IMPORT_QUEUE.send(job, { delaySeconds: continuationDelay });
    return "advanced";
  } catch (error) {
    if (error instanceof ManualOriginAuthorityDenied) {
      if (error.withdrawn) {
        // Authority was explicitly refused immediately before an unstarted
        // origin. The existing leased cursor must also prove nothing at this
        // boundary was captured or handed to the catalog queue.
        const [owner, request, plan, position, currentLease] = await Promise.all([
          bucket.get(ACTIVE_KEY), bucket.get(prefix + "request.json"), bucket.get(prefix + "plan.json"),
          bucket.get(prefix + "position.json"), bucket.get(leaseKey),
        ]);
        const global = await owner?.json<ManualDiscoverCollectionJob>();
        const bound = await request?.json<ManualDiscoverCollectionJob>();
        if (!originBoundary || !owner?.etag || !global || !same(global, job) ||
            !request?.etag || !bound || !same(bound, job) || !plan?.etag ||
            currentLease?.etag !== lease || (position?.etag ?? null) !== originBoundary.positionEtag ||
            !await cleanOriginBoundary(env, prefix, originBoundary.cursor, originBoundary.page, (await plan.json<Plan>()).entries[originBoundary.cursor])) {
          throw new Error("manual_terminal_checkpoint_unverified");
        }
        const terminal: StopCheckpoint = {
          kind: "origin_authority_unavailable", run_id: job.run_id, cursor: originBoundary.cursor,
          ...(originBoundary.page ? { index_page: originBoundary.page } : {}),
          request_etag: request.etag, plan_etag: plan.etag, position_etag: originBoundary.positionEtag,
          active_etag: owner.etag, lease_etag: lease, held_at: stamp(),
        };
        if (!await bucket.put(prefix + "hold.json", JSON.stringify(terminal), createOnce)) {
          throw new Error("manual_terminal_checkpoint_unverified");
        }
        return "held";
      }
      return "denied";
    }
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
