import {
  ROOT, prefix, stamp, today, objectOptions, createOnce, claim, read, objects, dispatch, lookup,
  indexSelection, requestProjection, consumeProjectionWake, withJobLease, type DailyEnv,
} from "./reading-store";
import { scheduleAuthorFeeds, runAuthorFeed, type AuthorFeedJob } from "./daily-author-feeds";
// The scheduler owns intake. Queue messages carry only day, stage and digest.
// A completed day requires per-article receipts and an approved serving projection.
import { isEdgeCostKillSwitchActive } from "./cost-budget-guard";
import {
  assessCatalogBatch, CURATED_DISCOVER_SOURCES, dailyDiscoverCollectionState, hasPendingDiscoverCaptureCheckpoint,
  isRecentAssessment, refreshDiscoverCatalog,
  type DiscoverCatalogArticle, type DiscoverCatalogSnapshot,
} from "./discover";
import {
  inspectRecoveryOrigin, isRecoverableOriginReason, readingProofMetadata, validProofCoverUrl, validProofPublishedAt,
} from "./discover-reading";
import { rssOnlyItem, rssOnlyOrigins } from "./rss-only";
import { readAllowance } from "./firecrawl-allowance";
import { recoverScheduledArticle, type RecoveryEnv } from "./firecrawl-recovery";
import { qualifiesForPublication, qualifiesForRecovery } from "./reading-policy";
import {
  estimateJevCostUsd, isJevConfigured, JEV_ARTICLE_INTEL_VERSION,
  matchesCatalogJevEvidence, readJevBudgetLedger, resolveJevBudgetCapUsd,
} from "./jev";
import {
  isArchive, isAcceptedReading, isFreshProof, recentlyVerified, publicationDigests, storedArticleDigests, PUBLISHED_READING_KEY,
  readingDigest, readingKey, validPublicText,
} from "./public-reading";
import { discoverCatalogWitnessKey } from "./discover-metadata";
import {
  acquisitionEvidence, activeReadingSources, canReadLink, currentReviewRows, invalidateServingActiveReadingSourcesCache,
  publicationReadingEvidence, readDailyCatalog, revalidateArticles, scanCatalog, syncReadingDecisions,
  type CatalogLane, type HistoryCursors,
} from "./reading-catalog";
import type { WebExtractResponse } from "./extract";
import { PUBLICATION_INDEXES } from "./publication-index";
import {
  buildDiscoverRecommendations, readDiscoverRecommendationGate, ordinaryRecommendationPublishers,
} from "./discover-exposure";
import {
  loadDiscoverOperatingPolicy,
} from "./discover-operating-policy";
import { compareRecommendationValue } from "./discover-ranking";
import { buildAndWriteDiscoverCardChrome } from "./discover-card-chrome";

type Stage = "free" | "recovery";
// Only the active publisher directory may establish a direct relationship.
// A reviewed link supplied by a third-party curator has no alias authority.
type Item = DiscoverCatalogArticle & { direct_publisher?: boolean };
export type DailyReadingJob =
  | AuthorFeedJob
  | { kind: "discover_cycle"; day: string }
  | { kind: "discover_publish"; day: string }
  | { kind: "discover_acquire"; day: string; stage: Stage; digest: string };

// Eligibility work and acquisition receipts have different completion rules.
// Only opaque catalog identifiers are retained as retry hints. They confer
// no rights: a later reader obtains current metadata and verifies every pin.
interface Qualification {
  status: "pending" | "complete";
  pending: string[];
  feed_pending?: number;
}
const pendingCount = (q?: Qualification) => (q?.pending.length ?? 0) + (q?.feed_pending ?? 0);
interface Progress {
  qualification?: Qualification;
  day: string;
  cursors: HistoryCursors;
  deferred: Item[];
}

interface Selection {
  qualification?: Qualification;
  day: string;
  started: string;
  cursors: HistoryCursors;
  scanned: ScanCounts;
  unavailable: CatalogLane[];
  items: Item[];
  // Reviewed metadata is not part of the acquisition set or publication proof.
  metadataDecisions?: Item[];
  reused: number;
  classified: number;
  cost: number;
  error: string | null;
}
type ScanCounts = Record<CatalogLane, number>;

interface RecoveryPlan {
  selected: string[];
  deferred: string[];
  cooling: number;
  eligible: number;
  unavailable?: boolean;
}

const PROGRESS = ROOT + "progress.json";
const QUALIFICATION = ROOT + "qualification.json";
const HOLD = "qualification-hold-v1";
type Ledger = { day: string; qualification: Qualification };

// The predecessor only recognizes the *presence* of complete.json. A hold is
// a stop signal to it, explicitly NOT a publication receipt for operations.
// Never claim all work finished while a signed-in reader can see a subset.
function hold(day: string) {
  return { day, schema: HOLD, complete: false, state: "qualification_pending", receipt: "released.json" };
}

async function persistQualification(env: DailyEnv, day: string, qualification: Qualification) {
  const bucket = env.CONTENT_BUCKET;
  const head = await bucket.get(QUALIFICATION);
  const current = await head?.json<Ledger>();
  const value = JSON.stringify({ day, qualification });
  if ((current && current.day > day) || day !== today()) throw Error("cycle_expired");
  if (current?.day === day) {
    if (JSON.stringify(current) !== value) throw Error("qualification_conflict");
    return;
  }
  if ((head && !head.etag) || !await bucket.put(QUALIFICATION, value, {
    ...objectOptions, onlyIf: head ? { etagMatches: head.etag } : { etagDoesNotMatch: "*" },
  })) throw Error("qualification_conflict");
  if (JSON.stringify(await read<Ledger>(env, QUALIFICATION)) !== value) throw Error("qualification_conflict");
}

async function stagePending(env: DailyEnv, selection: Selection) {
  const { day, qualification } = selection;
  if (!qualification || !pendingCount(qualification) || qualification.status !== "pending") throw Error("qualification_conflict");
  await persistQualification(env, day, qualification);
  const stop = JSON.stringify(hold(day));
  const key = prefix(day) + "complete.json";
  if (!await env.CONTENT_BUCKET.put(key, stop, { ...createOnce, customMetadata: { barrier: HOLD } })) {
    const previous = await env.CONTENT_BUCKET.get(key);
    if (previous?.customMetadata?.barrier !== HOLD || await previous.text() !== stop) {
      throw Error("publication_changed");
    }
  }
}
function enabled(env: RecoveryEnv): env is DailyEnv {
  return Boolean(env.CONTENT_BUCKET && env.IMPORT_QUEUE && env.DISCOVER_AUTOMATIC_READING === "true" &&
    env.DISCOVER_PUBLIC_READING === "true");
}

export function classificationUnavailable(catalog: DiscoverCatalogSnapshot) {
  return !catalog.feed_review_pending && !!catalog.jev_last_error && catalog.items.some(i => i.content_kind === "article") &&
    !catalog.items.some(i => i.content_kind === "article" && i.jev_assessed && isRecentAssessment(i));
}

export type DailyReadingPhase = "start" | "completion" | "marker" |
  "catalog" | "lease" | "collection" | "enqueue";

// Never send an arbitrary exception message, name, body, key, or request.
export function dailyReadingFailureCode(error: unknown) {
  if (error instanceof Error) {
    switch (error.message) {
      case "invalid_catalog_object":
        switch (error.cause) {
          case "key": return "catalog_key";
          case "range": return "catalog_range";
          case "bytes": return "catalog_bytes";
          default: return "invalid_catalog_object";
        }
      case "empty_daily_catalog": return "empty_daily_catalog";
      case "daily_classifier_unavailable": return "daily_classifier_unavailable";
    }
    if (error instanceof SyntaxError) return "invalid_format";
    if (error instanceof TypeError) return "type_error";
  }
  return "unavailable";
}

// The existing quarter-hour tick is a watchdog. It never re-runs completed
// collection, a successful charge, or a finished day's publication.
export async function scheduleDailyReading(
  env: RecoveryEnv, at: Date, ctx?: ExecutionContext, phase?: (stage: DailyReadingPhase) => void,
) {
  const day = at.toISOString().slice(0, 10);
  if (!enabled(env) || day !== today()) return;
  invalidateServingActiveReadingSourcesCache(env);
  if (at.getUTCHours() >= 4 && env.DISCOVER_DAILY_AUTHOR_RSS === "true") {
    await scheduleAuthorFeeds(env, day).catch(() => console.warn("discover_author_intake_unavailable", day));
  }
  phase?.("completion");
  // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
  if (at.getUTCHours() < 5 || await publicationFinished(env, day)) return;
  phase?.("marker");
  const collection = await dailyDiscoverCollectionState(env, day);
  if (collection === "verified_empty") return;
  const due = collection === "due";
  phase?.("catalog");
  const current = due ? null : await readDailyCatalog(env, day).catch((error: Error) => {
    if (error.message !== "reading_catalog_not_current") throw error;
    return null;
  });
  if (!current || classificationUnavailable(current)) {
    phase?.("lease");
    if (!await claim(env, day, "collection", 14 * 60)) return;
    phase?.("collection");
    const catalog = await refreshDiscoverCatalog(env, ctx, undefined, { dailyRunDate: day });
    if (catalog.collection_continuation_pending) return;
    if (catalog.collection_verified_empty && await dailyDiscoverCollectionState(env, day) === "verified_empty") return;
    if (!catalog.items.length) throw new Error("empty_daily_catalog");
    if (classificationUnavailable(catalog)) throw new Error("daily_classifier_unavailable");
  }
  phase?.("enqueue");
  if (day === today()) await env.IMPORT_QUEUE.send({ kind: "discover_cycle", day } satisfies DailyReadingJob);
}

// Recommendation ordering lives in discover-ranking.ts (`compareRecommendationValue`)
// so flagship evergreen_deep essays compete alongside fresh articles while stale
// non-evergreen news stays behind fresh items.

async function reusable(item: Item) {
  return item.jev_assessed && item.jev_intel_version === JEV_ARTICLE_INTEL_VERSION &&
    isRecentAssessment(item) && await matchesCatalogJevEvidence(item, item);
}

// Preserve daily supply through month end. Allocate at most 30% of each
// remaining day's Jev allowance to supplemental work, with new authors first.
export function supplementalLimits(day: string, remainingUsd: number) {
  const start = new Date(day + "T00:00:00Z");
  const end = Date.UTC(start.getUTCFullYear(), start.getUTCMonth() + 1, 1);
  const days = (end - start.getTime()) / 86400_000;
  const quota = Math.min(300, Math.max(0, Math.floor(0.30 * remainingUsd / days / estimateJevCostUsd(2000))));
  const recent = Math.min(150, Math.ceil(quota / 2));
  const priority = Math.min(100, Math.ceil((quota - recent) * 0.4));
  return { recent, priority, archive: quota - recent - priority };
}

async function dailyPublicationInput(env: DailyEnv, day: string) {
  // Pin the CAS parent before the catalog or source evidence. A competing
  // publication wins; neither a new approval nor a carry can overwrite it.
  const current = await env.CONTENT_BUCKET.get(PUBLISHED_READING_KEY);
  if (current && !current.etag) throw new Error("missing_publication_etag");
  const catalog = await readDailyCatalog(env, day);
  let parsed: Promise<DiscoverCatalogSnapshot> | undefined;
  return {
    current, catalog, previous: () => current && (parsed ??= current.json<DiscoverCatalogSnapshot>()),
  };
}
type DailyPublicationInput = Awaited<ReturnType<typeof dailyPublicationInput>>;

async function select(env: DailyEnv, day: string, input: DailyPublicationInput): Promise<Selection> {
  const { catalog } = input;
  const started = stamp();
  const previous = await read<Progress>(env, PROGRESS);
  const independent = await read<Ledger>(env, QUALIFICATION);
  if (independent && independent.day >= day) throw Error("qualification_conflict");
  // A prior rollback may have overwritten progress with a legacy shape.
  // The independent receipt is never a grant; only an ID retry hint.
  const priorQualification = independent?.qualification ?? previous?.qualification;
  // Fresh arrivals are a rolling head. Persist continuations only for history,
  // ignoring any recent cursor from a previous version of the Worker.
  const from: HistoryCursors = {
    priority: previous?.cursors.priority ?? "",
    archive: previous?.cursors.archive ?? "",
  };
  const cursors = { ...from };
  const scanned: ScanCounts = { recent: 0, priority: 0, archive: 0 };
  const sources = await activeReadingSources(env);
  if (!sources) throw new Error("reading_sources_unavailable");
  const published = await input.previous();
  const settled = publicationDigests(published);
  const seen = new Set<string>();
  const items: Item[] = [];
  for (const item of catalog.items) {
    const url = item.canonical_url;
    if (seen.has(url) || settled.has(digestOf(item))) continue;
    // A suppressed daily item must not return through a historical alias.
    seen.add(url);
    if (!canReadLink(item, env) || (catalog.feed_review_pending && !item.jev_assessed)) continue;
    const direct = sources(item, true);
    if (direct || sources(item)) items.push({ ...item, acquisition_lane: "daily", direct_publisher: direct });
  }
  const carried = (previous?.deferred ?? []).filter(i => !seen.has(i.canonical_url) && !settled.has(digestOf(i)) &&
    Date.now() - Date.parse(i.carried_from || "") < 7 * 86400_000);
  const stillValid = await revalidateArticles(env, day, carried);
  for (const item of carried) {
    if (stillValid.has(item.canonical_url)) {
      seen.add(item.canonical_url);
      // The directory may have changed after an earlier day's deferral.
      items.push({ ...item, direct_publisher: sources(item, true) });
    }
  }
  // Independent lanes prevent a large import from exhausting new-work slots.
  // A cursor only advances after the resulting release has been published.
  const prior = previous && previous.day < day ?
    await read<Selection>(env, prefix(previous.day) + "selection.json") : undefined;
  const priorItems = [...prior?.items ?? [], ...prior?.metadataDecisions ?? []].filter(i => !settled.has(digestOf(i)));
  const byUrl = new Map(priorItems.map(i => [i.canonical_url, i]));
  const pending: Item[] = [];
  const ledger = await readJevBudgetLedger(env);
  const limits = supplementalLimits(day, resolveJevBudgetCapUsd(env) - ledger.estimated_cost_usd);
  // Limits pace new paid assessments. An exact recent decision is independent
  // of today's spending capacity. Keep the same bounded metadata windows for
  // known prior receipts, with no unqualified fetch or provider dispatch.
  const hasReviews = !!priorItems.some(item => item.catalog_source_id && item.jev_assessed)
    || !!priorQualification?.pending.length;
  const noBudget = !limits.recent;
  const available = isJevConfigured(env) && !isEdgeCostKillSwitchActive(env);
  let reused = 0;
  const unavailable: CatalogLane[] = [];
  const lookup = noBudget && hasReviews
    ? { recent: 150, priority: 60, archive: 90 } : { ...limits };
  const previousDecision = async (candidate: Item) => {
    const decision = byUrl.get(candidate.canonical_url);
    if (!decision || !candidate.catalog_source_id || decision.id !== candidate.id ||
      decision.catalog_source_id !== candidate.catalog_source_id || decision.source_domain !== candidate.source_domain ||
      decision.author_name !== candidate.author_name || decision.published_at !== candidate.published_at ||
      !await reusable(decision) || !await matchesCatalogJevEvidence(candidate, decision)) return;
    return decision;
  };
  const admitted = async (rows: Item[], receiptsOnly = false) => {
    for (let item of rows) {
      if (seen.has(item.canonical_url) || settled.has(digestOf(item))) continue;
      const priorItem = await previousDecision(item);
      if (!priorItem && receiptsOnly) continue;
      seen.add(item.canonical_url);
      if (priorItem) {
        item = { ...priorItem, ...item, topics: priorItem.topics };
        reused++;
      } else {
        pending.push(item);
      }
      items.push(item);
    }
  };
  // A rolling head and a changing metadata sort cannot be used as a
  // retry log. Carry IDs (never old authorization) forward even when the
  // ranked page no longer contains them. A full retry page applies back
  // pressure to *new work*; it does not delete or cap the inventory.
  const publishedIds = new Set(published?.items.map(item => item.id));
  const debt = (priorQualification?.pending ?? []).filter(id => !publishedIds.has(id));
  const capacity = lookup.recent + lookup.priority + lookup.archive;
  const reconsider = debt.slice(0, Math.min(64, capacity));
  const retry = new Set(debt.slice(reconsider.length));
  if (reconsider.length) {
    const current = await currentReviewRows(env, reconsider).catch(() => null);
    if (current) await admitted(current);
    else {
      if (!unavailable.includes("recent")) unavailable.push("recent");
      for (const id of reconsider) retry.add(id);
    }
    // Reserve enough space for the unresolved old page even if this whole
    // window times out. No failed model call can grow the queue without bound.
    const remaining = Math.max(0, capacity - debt.length);
    for (const lane of ["recent", "priority", "archive"] as const) {
      lookup[lane] = Math.floor(lookup[lane] * remaining / capacity);
    }
  }
  // Preserve verified decisions even when a cursor has already moved past
  // them. Their old article dates are irrelevant, but the assessment must be
  // fresh and source/version/metadata must still match the current authority.
  if ((noBudget || !available || debt.length) && prior) {
    const reusableById = priorItems.filter(item => item.catalog_source_id && !seen.has(item.canonical_url) &&
      item.jev_assessed && isRecentAssessment(item));
    for (let offset = 0; offset < reusableById.length; offset += 200) {
      const page = reusableById.slice(offset, offset + 200);
      const fresh = await currentReviewRows(env, page.map(i => i.id)).catch(() => null);
      if (!fresh) { if (!unavailable.includes("archive")) unavailable.push("archive"); continue; }
      // A content change is future pending work, not a license to charge a
      // new call from the free revisit allowance.
      await admitted(fresh, true);
    }
  }
  for (const lane of ["recent", "priority", "archive"] as const) {
    const limit = lookup[lane];
    if (!limit) continue;
    const page = await scanCatalog(env, lane, from, limit).catch(() => null);
    if (!page) {
      // A supplemental reader outage never blocks the independent media release.
      // History retains its last committed cursor. Recent starts fresh tomorrow.
      unavailable.push(lane);
      continue;
    }
    scanned[lane] = page.scanned;
    if (lane !== "recent") cursors[lane] = page.next;
    await admitted(page.items);
  }
  // A missing classifier, a provider failure, or an exhausted allowance
  // is not a negative decision. Keep those identities off the acquisition queue and preserve
  // their cursor, never drop the unrelated *already verified* rows with them.
  const canAssess = pending.length > 0 && available && !noBudget;
  // The daily exclusive selector lease may expire after a network failure.
  // A durable before-dispatch reservation prevents an overlapping invocation
  // from paying for the same inputs a second time. Lost response => pending.
  const reserved = canAssess && await env.CONTENT_BUCKET.put(prefix(day) + "review-dispatch.json",
    JSON.stringify({ids: pending.map(item => item.id), started}), createOnce);
  const result = reserved ? await assessCatalogBatch(env, pending) : undefined;
  const undecided = new Set(pending.filter(item => !item.jev_assessed));
  for (const item of undecided) retry.add(item.id);
  for (const item of pending) if (item.jev_assessed) retry.delete(item.id);
  const qualification: Qualification = {
    status: retry.size || catalog.feed_review_pending ? "pending" : "complete",
    ...(catalog.feed_review_pending ? { feed_pending: catalog.feed_review_pending } : {}),
    pending: [...retry],
  };
  // Partial classifier failures are reflected in the release. Retry that page
  // tomorrow and reuse decisions that were already successful.
  for (const lane of ["priority", "archive"] as const) {
    if (pending.some(i => i.acquisition_lane === lane && !i.jev_assessed)) {
      cursors[lane] = from[lane];
    }
  }
  const qualified = items.filter(item => !undecided.has(item)).sort(compareRecommendationValue);
  const bodyEligible = qualified.filter(item => item.content_kind !== "article" || canReadLink(item, env));
  const bodyIds = new Set(bodyEligible);
  const metadataDecisions = qualified.filter(item => !bodyIds.has(item) && item.catalog_source_id);
  return { day, started, cursors, scanned, unavailable,
    items: bodyEligible, ...(metadataDecisions.length ? { metadataDecisions } : {}), reused, qualification,
    classified: result?.jevEnrichedCount ?? 0, cost: result?.jevEstimatedCostUsd ?? 0,
    error: noBudget ? "budget_reserved_for_fresh" :
      undecided.size && !available ? "jev_unavailable" :
      undecided.size || result?.jevLastError || catalog.jev_last_error ? "classifier_partial" : null };
}

const receiptKey = (day: string, stage: Stage) => prefix(day) + stage + "/";
const outcome = (obj?: R2Object) => obj?.customMetadata?.outcome || "unknown";
const digestOf = (item: Item) => readingDigest(item.canonical_url);

async function fanOut(env: DailyEnv, selection: Selection, stage: Stage, pending: Item[]) {
  const { day } = selection;
  if (!pending.length || !await claim(env, day, "dispatch-" + stage, 14 * 60)) return;
  await indexSelection(env, day, "reading", selection.items, digestOf);
  const nextOrigin = new Map<string, number>();
  let last = 0;
  const messages = pending.map((item, i) => {
    const host = new URL(item.canonical_url).hostname;
    const delaySeconds = Math.max(nextOrigin.get(host) ?? 0, stage === "free" ? Math.floor(i / 2) : 6 * i);
    nextOrigin.set(host, delaySeconds + 4);
    last = Math.max(last, delaySeconds);
    return { body: { kind: "discover_acquire", day, stage, digest: digestOf(item) } satisfies DailyReadingJob, delaySeconds };
  });
  await dispatch(env, messages);
  await env.IMPORT_QUEUE.send({ kind: "discover_cycle", day } satisfies DailyReadingJob,
    { delaySeconds: last + 60 });
}

async function freeReading(
  env: DailyEnv, item: Item, attempt: number, stillEligible: () => Promise<boolean>,
) {
  const url = item.canonical_url;
  const bucket = env.CONTENT_BUCKET;
  const key = readingKey(url);
  const existing = await bucket.get(key);
  // Only provisional, unpublished work reaches this path.
  if (existing && recentlyVerified(existing.uploaded) &&
      validPublicText(await existing.json<WebExtractResponse>().catch(() => null), url)) return "cached";
  // Selection is not an enduring permission. The existing origin cache does
  // not call a third party. Authorize network-bound work at its point of use.
  if (!await stillEligible()) return "eligibility_changed";
  const origin = await inspectRecoveryOrigin(url, env, {
    stage: "free", beforeRedirect: stillEligible,
    sourceDomain: item.catalog_source_id || item.direct_publisher ? item.source_domain : undefined,
    feedTrailingSlash: item.feed_trailing_slash,
  });
  if (origin.reason === "public_full") {
    if (!await stillEligible()) return "eligibility_changed";
    if (existing && !existing.etag) throw new Error("missing_proof_etag");
    const saved = await bucket.put(key, JSON.stringify(origin.article), {
      ...objectOptions, onlyIf: existing ? { etagMatches: existing.etag } : { etagDoesNotMatch: "*" },
      customMetadata: readingProofMetadata(origin.article, stamp()),
    });
    if (!saved) throw new Error("proof_changed");
    return "saved";
  }
  const detail = origin.reason === "stop" ? origin.detail || "stop" : origin.reason;
  if (attempt < 3 && /^(?:transient|http_5(?!20)\d\d)$/.test(detail)) throw new Error("transient_origin");
  return detail;
}

async function acquire(env: DailyEnv, job: Extract<DailyReadingJob, { kind: "discover_acquire" }>, attempt: number) {
  const { day, stage, digest } = job;
  if (!/^[0-9a-f]{64}$/.test(digest) || (stage !== "free" && stage !== "recovery")) return;
  const receipt = receiptKey(day, stage) + digest;
  const existing = await env.CONTENT_BUCKET.get(receipt);
  if (existing) {
    if (["cached", "saved"].includes(outcome(existing))) await requestProjection(env, day);
    return;
  }
  const item = await lookup<Item>(env, day, "reading", digest);
  if (!item || digestOf(item) !== digest) return;
  const verify = acquisitionEvidence(env, day, item);
  const stillEligible = async () => day === today() && await verify() && day === today();
  let result: string;
  // A delayed or redelivered job may predate admission or an administrator withdrawal.
  if ((await storedArticleDigests(env.CONTENT_BUCKET)).has(digest)) {
    result = "settled";
  } else if (stage === "free" && !await qualifiesForPublication(item)) {
    // Keep a complete ledger and permit catalog feedback without requesting
    // a body which this decision could never admit.
    result = "editorial_skip";
  } else if (!canReadLink(item, env) || rssOnlyItem(item, await rssOnlyOrigins(env.CONTENT_BUCKET))) {
    result = "ineligible";
  } else if (stage === "free") {
    result = await freeReading(env, item, attempt, stillEligible);
  } else {
    const allowed = await read<RecoveryPlan>(env, prefix(day) + "recovery.json");
    if (!allowed?.selected.includes(digest)) return;
    // Only the stored plan grants a recheck. The common recovery function
    // re-reads source status, proof, allowance and evidence before any POST.
    result = await recoverScheduledArticle(env, day, {
      item, stillEligible,
    });
    // This retries only a lost reservation race. An ambiguous POST is never replayed.
    if (result === "duplicate_or_capped" && attempt < 3) {
      const budget = await readAllowance(env.CONTENT_BUCKET, day, env);
      if (!budget.reserved.includes(digest) &&
          (isArchive(item) ? budget.historyRemaining : budget.remaining) > 0) throw new Error("reservation_busy");
    }
  }
  await env.CONTENT_BUCKET.put(receipt, JSON.stringify({ at: stamp(), result }), {
    ...createOnce, customMetadata: { outcome: result },
  });
  if (["saved", "cached"].includes(result) && day === today()) await requestProjection(env, day);
}

async function chooseRecovery(env: DailyEnv, day: string, items: Item[], receipts: Map<string, R2Object>) {
  const enabled = env.FIRECRAWL_DAILY_ENABLED === "true" && !isEdgeCostKillSwitchActive(env);
  const allowance = await readAllowance(env.CONTENT_BUCKET, day, env).catch(() => null);
  const recent = await objects(env.CONTENT_BUCKET, "ops/firecrawl-recovery/v1/recent/").catch(() => null);
  const plan: RecoveryPlan = { selected: [], deferred: [], eligible: 0, cooling: 0 };
  let history = 0;
  for (const item of [...items].sort(compareRecommendationValue)) {
    const digest = digestOf(item);
    const status = outcome(receipts.get(digest));
    if (!isRecoverableOriginReason(status) || !await qualifiesForRecovery(item)) continue;
    plan.eligible++;
    if (!allowance || !recent) {
      plan.deferred.push(digest);
      plan.unavailable = true;
      continue;
    }
    const prior = recent.get(digest);
    if (allowance.reserved.includes(digest) || (prior && Date.now() - prior.uploaded.getTime() < 7 * 86400_000)) {
      plan.cooling++;
      continue;
    }
    if (!enabled || plan.selected.length >= allowance.remaining || (isArchive(item) && history >= allowance.historyRemaining)) {
      plan.deferred.push(digest);
      continue;
    }
    if (isArchive(item)) history++;
    plan.selected.push(digest);
  }
  return plan;
}

function totals(receipts: Map<string, R2Object>) {
  const counts: Record<string, number> = {};
  for (const entry of receipts.values()) {
    const status = outcome(entry);
    counts[status] = (counts[status] || 0) + 1;
  }
  return counts;
}

async function publish(
  env: DailyEnv, input: DailyPublicationInput, selection: Selection,
  free: Map<string, R2Object>, paid: Map<string, R2Object>,
) {
  const { day, items } = selection;
  const { current, catalog } = input;
  const baseOperatingPolicy = await loadDiscoverOperatingPolicy(env, { fresh: true });
  const previous = await input.previous();
  if (previous && (!previous.automated || !Array.isArray(previous.items))) throw Error("invalid_reading_publication");
  if (previous?.daily_run_date && previous.daily_run_date > day) throw Error("cycle_expired");
  if (previous && readDiscoverRecommendationGate(previous, baseOperatingPolicy).state === "invalid") {
    throw new Error("invalid_discover_recommendations");
  }
  // 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
  const settled = publicationDigests(previous);
  const withdrawn = new Set(previous?.withdrawn_article_digests);
  const retained: Item[] = [];
  for (const item of previous?.items ?? []) {
    if (!isAcceptedReading(item) || withdrawn.has(digestOf(item))) continue;
    const cutoff = item.approval_proof_cutoff_at ?? item.carried_from ?? previous!.generated_at;
    retained.push(item.approval_proof_cutoff_at === undefined ? { ...item, approval_proof_cutoff_at: cutoff } : item);
  }
  const eligibleForHead = items.filter((item) => {
    const digest = digestOf(item);
    if (settled.has(digest)) return false;
    const status = outcome(paid.get(digest) || free.get(digest));
    return ["saved", "cached", "reused"].includes(status);
  });
  const PUBLISH_HEAD_CONCURRENCY = 16;
  const checkedCandidates = new Array<Item | null>(eligibleForHead.length).fill(null);
  let nextHeadIndex = 0;
  const headWorkers = Math.min(PUBLISH_HEAD_CONCURRENCY, eligibleForHead.length);
  await Promise.all(
    Array.from({ length: headWorkers }, async () => {
      while (nextHeadIndex < eligibleForHead.length) {
        const idx = nextHeadIndex++;
        const item = eligibleForHead[idx];
        if (!await qualifiesForPublication(item)) continue;
        const key = readingKey(item.canonical_url);
        const proof = await env.CONTENT_BUCKET.head(key);
        if (!proof || proof.key !== key || !isFreshProof(proof.uploaded)) continue;
        const words = Number(proof.customMetadata?.words || 0);
        const proofCover = !item.cover_image_url ? validProofCoverUrl(proof.customMetadata?.hero_image_url) : null;
        const proofPublishedAt = !item.published_at ? validProofPublishedAt(proof.customMetadata?.published_at) : null;
        const enriched = {
          ...(words >= 200 ? { word_count: words, reading_time_minutes: Math.ceil(words / 225) } : {}),
          ...(proofCover ? { cover_image_url: proofCover } : {}),
          ...(proofPublishedAt ? { published_at: proofPublishedAt } : {}),
        };
        checkedCandidates[idx] = { ...item, ...enriched, jev_answers: undefined, direct_publisher: undefined, feed_trailing_slash: undefined };
      }
    }),
  );
  const candidates: Item[] = checkedCandidates.filter((item): item is Item => item !== null);
  // Independent sources must not withhold the verified media release when
  // PostgreSQL cannot recheck a supplemental row. Retry the missing verification
  // before finalizing any cursors or claiming a complete day.
  const media = candidates.filter(item => !item.catalog_source_id);
  const episodes = catalog.items.filter(i => i.content_kind === "podcast_episode");
  const evidence = publicationReadingEvidence(env, day, catalog);
  const directory = episodes.length ? await evidence.directory() : undefined;
  const approved = await evidence.verify(media);
  const supplemental = await evidence.verify(candidates.filter(item => item.catalog_source_id))
    .catch(() => null);
  if (!supplemental && !approved.size) throw new Error("catalog_verification_unavailable");
  for (const url of supplemental ?? []) approved.add(url);
  const effectiveAt = stamp();
  const additions = candidates.filter(item => approved.has(item.canonical_url))
    .map(item => ({ ...item, approval_proof_cutoff_at: effectiveAt }));
  const pool = new Map<string, Item>(retained.map(i => [i.canonical_url, i]));
  for (const item of additions) pool.set(item.canonical_url, item);
  const podcasts = episodes.filter(i => directory?.(i) && !pool.has(i.canonical_url));
  const stored = [...pool.values(), ...podcasts];
  // A prior wake may already have published a subset of the current selection.
  const selected = new Set(items.map(digestOf));
  const articles = [...additions, ...retained.filter(item => previous?.daily_run_date === day &&
    selected.has(digestOf(item)) && Date.parse(item.approval_proof_cutoff_at || "") >= Date.parse(selection.started))];
  if (!articles.length && !podcasts.length && selection.qualification?.status === "pending") {
    return { articles: 0, podcasts: 0, new_articles: 0, archive_articles: 0,
      excluded_at_release: candidates.length, held: true };
  }
  if (day !== today()) throw new Error("cycle_expired");
  // Reuse directory evidence already used for verification. Carry-forward
  // works are in the ranked input, alongside new approvals, never replaced.
  const confirmed = await evidence.directory().catch(() => null);
  const operatingPolicy = confirmed?.operatingPolicy ?? baseOperatingPolicy;
  const ordinary = ordinaryRecommendationPublishers(CURATED_DISCOVER_SOURCES, [
    ...(confirmed?.ordinaryRecommendationHosts ?? []),
    ...PUBLICATION_INDEXES.map(source => source.domain),
  ], operatingPolicy);
  const recommendations = buildDiscoverRecommendations(
    [...stored].sort(compareRecommendationValue), day, ordinary, previous?.recommendations, operatingPolicy,
  );
  if (day !== today()) throw new Error("cycle_expired");
  const released: DiscoverCatalogSnapshot = {
    ...catalog, daily_run_date: day, recommendations, items: stored, item_count: stored.length, podcast_item_count: podcasts.length,
    podcast_sources_checked: podcasts.length > 0,
    automated: true, collection_only: undefined,
    jev_last_error: selection.error, generated_at: effectiveAt,
    unproved_prior_approvals: previous?.unproved_prior_approvals,
    withdrawn_article_digests: previous?.withdrawn_article_digests,
  };
  await persistReleasedSnapshot(env, day, catalog, released, current);
  // Project only lightweight author/domain pairs and drop large snapshot references before chrome build.
  const chromeInputs = stored.map((item) => ({
    source_domain: item.source_domain,
    author_name: item.author_name,
  }));
  await buildAndWriteDiscoverCardChrome({ CONTENT_BUCKET: env.CONTENT_BUCKET }, chromeInputs).catch(() => null);
  if (!supplemental) throw new Error("catalog_verification_unavailable");
  return {
    articles: articles.length, podcasts: podcasts.length,
    recommendation_count: recommendations.keys.length,
    recommendation_keys: recommendations.keys,
    pool_articles: pool.size, retained_articles: pool.size - articles.length,
    new_articles: articles.filter(i => !isArchive(i)).length,
    archive_articles: articles.filter(isArchive).length,
    excluded_at_release: candidates.length - additions.length,
  };
}

async function persistReleasedSnapshot(
  env: DailyEnv,
  day: string,
  catalog: DiscoverCatalogSnapshot,
  released: DiscoverCatalogSnapshot,
  current: R2Object | null | undefined,
): Promise<void> {
  const written = await env.CONTENT_BUCKET.put(PUBLISHED_READING_KEY, JSON.stringify(released), {
    ...objectOptions, onlyIf: current ? { etagMatches: current.etag } : { etagDoesNotMatch: "*" },
  });
  if (!written) throw new Error("publication_changed");
  // Keep the day witness for outstanding, unpublished work during rollover.
  if (catalog.daily_run_date === day && /^\d{4}-\d{2}-\d{2}$/.test(day)) {
    await env.CONTENT_BUCKET.put(discoverCatalogWitnessKey(day), JSON.stringify(catalog), createOnce).catch(() => {});
  }
}

// Expire only private work shards. Public article bodies have no age limit.
async function discardExpiredWork(env: DailyEnv, day: string) {
  const bucket = env.CONTENT_BUCKET;
  const stale: string[] = [];
  const cutoff = new Date(Date.parse(day) - 8 * 86400_000).toISOString().slice(0, 10);
  const dir = prefix(cutoff);
  const old = await objects(bucket, dir);
  for (const [suffix, obj] of old) {
    if (suffix !== "complete.json" && suffix !== "released.json" && suffix !== "author-summary.json") stale.push(obj.key);
  }
  if (/^\d{4}-\d{2}-\d{2}$/.test(cutoff)) {
    stale.push(discoverCatalogWitnessKey(cutoff));
  }
  for (let i = 0; i < stale.length; i += 500) await bucket.delete(stale.slice(i, i + 500));
}

async function persistDecisions(env: DailyEnv, selection: Selection) {
  const { day, items, metadataDecisions = [] } = selection;
  const rows = [...items, ...metadataDecisions].filter(i => i.catalog_source_id && i.jev_assessed && i.jev_assessed_at &&
    Date.parse(i.jev_assessed_at) >= Date.parse(selection.started));
  const totals = { accepted: 0, blocked: 0 };
  for (let offset = 0; offset < rows.length; offset += 25) {
    const key = prefix(day) + "tag-batches/" + offset + ".json";
    let ack = await read<typeof totals>(env, key);
    if (!ack) {
      ack = await syncReadingDecisions(env, day, offset, rows.slice(offset, offset + 25));
      await env.CONTENT_BUCKET.put(key, JSON.stringify(ack), createOnce);
    }
    totals.accepted += ack.accepted;
    totals.blocked += ack.blocked;
  }
  return totals;
}

async function finish(
  env: DailyEnv, selection: Selection, free: Map<string, R2Object>, plan: RecoveryPlan,
  paid: Map<string, R2Object>, published: Awaited<ReturnType<typeof publish>>,
) {
  const { day, items } = selection;
  const tag_sync = await persistDecisions(env, selection);
  const budget = await readAllowance(env.CONTENT_BUCKET, day, env).catch(() => null);
  const waiting = new Set(plan.deferred);
  for (const [digest, obj] of paid) {
    if (["duplicate_or_capped", "no_credits", "disabled", "credit_check_failed", "source_directory_unavailable"].includes(outcome(obj)) &&
        !budget?.reserved.includes(digest)) waiting.add(digest);
  }
  const deferred = items.filter(i => waiting.has(digestOf(i))).map(i => ({ ...i, carried_from: i.carried_from || selection.started }));
  const progress: Progress = { day, cursors: selection.cursors, qualification: selection.qualification, deferred };
  const pendingQualification = pendingCount(selection.qualification);
  const receipt = {
    day, started_at: selection.started, ...(pendingQualification
      ? { released_at: stamp(), pending_qualification: pendingQualification }
      : { completed_at: stamp() }), scanned: selection.scanned, unavailable: selection.unavailable,
    selected: items.length, history: items.filter(isArchive).length, recent_author: items.filter(i => i.acquisition_lane === "recent").length,
    classified: selection.classified, tag_sync, jev_reused: selection.reused, jev_cost: selection.cost, jev_error: selection.error,
    free: totals(free), qualified_gaps: plan.eligible, cooling: plan.cooling, recovery: totals(paid),
    allowance_status: budget && !plan.unavailable ? "ok" : "unavailable",
    reserved: budget?.reserved.length ?? null, history_reserved: budget?.historyUsed ?? null, used_30d: budget?.used30d ?? null,
    deferred: deferred.length, published,
  };
  if (day !== today()) throw new Error("cycle_expired");
  if (selection.qualification && !pendingQualification) await persistQualification(env, day, selection.qualification);
  const last = await env.CONTENT_BUCKET.get(PROGRESS);
  const latest = await last?.json<Progress>();
  if ((latest && latest.day > day) || day !== today()) throw new Error("cycle_expired");
  const summary = JSON.stringify(progress);
  if (latest?.day === day) {
    if (JSON.stringify(latest) !== summary) throw new Error("reading_progress_conflict");
  } else if ((last && !last.etag) || !await env.CONTENT_BUCKET.put(PROGRESS, summary, {
    ...objectOptions, onlyIf: last ? { etagMatches: last.etag } : { etagDoesNotMatch: "*" },
  })) throw new Error("reading_progress_conflict");
  await env.CONTENT_BUCKET.put(prefix(day) + (pendingQualification ? "released.json" : "complete.json"), JSON.stringify(receipt), createOnce);
  const logged = { ...receipt, published: { ...published, recommendation_keys: undefined } };
  console.log(pendingQualification ? "discover_publication_pending_review" : "discover_publication_complete", JSON.stringify(logged));
  await discardExpiredWork(env, day).catch(() => console.warn("discover_cleanup_failed", day));
}

export async function publicationFinished(env: DailyEnv, day: string) {
  const marker = await env.CONTENT_BUCKET.get(prefix(day) + "complete.json");
  if (marker && marker.customMetadata?.barrier !== HOLD) return true;
  if (marker && await marker.text() !== JSON.stringify(hold(day))) throw Error("publication_changed");
  return !!await env.CONTENT_BUCKET.get(prefix(day) + "released.json");
}

async function advance(env: DailyEnv, day: string) {
  if (await publicationFinished(env, day)) return;
  if (await hasPendingDiscoverCaptureCheckpoint(env, day)) {
    const catalog = await refreshDiscoverCatalog(env, undefined, undefined, { dailyRunDate: day });
    if (catalog.collection_continuation_pending) return;
    if (catalog.collection_verified_empty && await dailyDiscoverCollectionState(env, day) === "verified_empty") return;
    if (!catalog.items.length) throw new Error("empty_daily_catalog");
    if (classificationUnavailable(catalog)) throw new Error("daily_classifier_unavailable");
  }
  const input = await dailyPublicationInput(env, day);
  if (classificationUnavailable(input.catalog)) throw new Error("daily_classifier_unavailable");
  const key = prefix(day) + "selection.json";
  let selection = await read<Selection>(env, key);
  if (!selection) {
    if (!await claim(env, day, "select", 12 * 60)) return;
    // A crash after writing the compatibility barrier must be recoverable
    // without losing approved rows or entering the model again. This private
    // provisional input is never accepted by an acquisition job.
    const provisional = prefix(day) + "review-selection.json";
    const staged = await read<Selection>(env, provisional);
    selection = staged || await select(env, day, input);
    if (selection.day !== day) throw Error("cycle_expired");
    if (pendingCount(selection.qualification)) {
      if (!staged && !await env.CONTENT_BUCKET.put(provisional, JSON.stringify(selection), createOnce)) return;
      await stagePending(env, selection);
    }
    if (!await env.CONTENT_BUCKET.put(key, JSON.stringify(selection), createOnce)) return;
  }
  const free = await objects(env.CONTENT_BUCKET, receiptKey(day, "free"));
  const pending = selection.items.filter(i => !free.has(digestOf(i)));
  if (pending.length) {
    await fanOut(env, selection, "free", pending);
    if (free.size) await publishApproved(env, input, selection, free);
    return;
  }

  const planKey = prefix(day) + "recovery.json";
  let plan = await read<RecoveryPlan>(env, planKey);
  if (!plan) {
    plan = await chooseRecovery(env, day, selection.items, free);
    if (!await env.CONTENT_BUCKET.put(planKey, JSON.stringify(plan), createOnce)) return;
  }
  const paid = await objects(env.CONTENT_BUCKET, receiptKey(day, "recovery"));
  const remaining = new Set(plan.selected.filter(digest => !paid.has(digest)));
  if (remaining.size) {
    if (!await env.CONTENT_BUCKET.get(prefix(day) + "free-release.json")) {
      const initial = await publish(env, input, selection, free, paid);
      await env.CONTENT_BUCKET.put(prefix(day) + "free-release.json", JSON.stringify(initial), createOnce);
    }
    return fanOut(env, selection, "recovery", selection.items.filter(i => remaining.has(digestOf(i))));
  }
  if (!await claim(env, day, "publish", 180)) return;
  const released = await publish(env, input, selection, free, paid);
  await finish(env, selection, free, plan, paid, released);
}

// This route has no selector, feed fetch, classifier, allowance or paid
// recovery side effects. A wake is not a grant; trust only stored work.
async function publishApproved(
  env: DailyEnv, input: DailyPublicationInput, selection: Selection, free: Map<string, R2Object>,
) {
  const day = selection.day;
  const plan = await read<RecoveryPlan>(env, prefix(day) + "recovery.json");
  const paid = plan ? await objects(env.CONTENT_BUCKET, receiptKey(day, "recovery")) : new Map<string,R2Object>();
  const authorized = new Set(plan?.selected || []);
  for (const key of paid.keys()) if (!authorized.has(key)) paid.delete(key);
  if (![...free.values(), ...paid.values()].some(r => ["saved", "cached"].includes(outcome(r)))) return;
  await publish(env, input, selection, free, paid);
}

async function reconcileApproved(env: DailyEnv, day: string) {
  await consumeProjectionWake(env, day);
  if (await publicationFinished(env, day)) return;
  const selection = await read<Selection>(env, prefix(day) + "selection.json");
  if (selection?.day !== day) return;
  const input = await dailyPublicationInput(env, day);
  const free = await objects(env.CONTENT_BUCKET, receiptKey(day, "free"));
  await publishApproved(env, input, selection, free);
}

export async function runDailyReading(env: RecoveryEnv, job: DailyReadingJob, attempt = 1) {
  if (!enabled(env) || job.day !== today()) return;
  if (job.kind === "discover_cycle") return advance(env, job.day);
  if (job.kind === "discover_publish") return reconcileApproved(env, job.day);
  if (!/^[0-9a-f]{64}$/.test(job.digest)) return;
  if (job.kind === "discover_author_feed") {
    return runAuthorFeed(env, job, attempt);
  }
  if (job.kind === "discover_acquire" && (job.stage === "free" || job.stage === "recovery")) {
    return withJobLease(env, job.day, job.stage, job.digest, () => acquire(env, job, attempt));
  }
}
