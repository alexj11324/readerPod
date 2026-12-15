/**
 * Private, non-serving inventory pass. No schedule, route, acquisition, model or
 * storage binding. The delivery adapter is responsible for a single atomic
 * receipt + cursor + digest replacement commit. No text is persisted here.
 */
import { canonicalizeUrl, type DiscoverCatalogArticle, type DiscoverEnv } from "./discover";
import type { WebExtractResponse } from "./extract";
import { matchesCatalogJevEvidence } from "./jev";
import { canReadLink, type PublicCatalogRow, type PublicPage } from "./reading-catalog";
import { qualifiesForPublication } from "./reading-policy";
import { firstPartyArticle, isFreshProof, readingDigest, READING_TTL, validPublicText } from "./public-reading";
import { rssOnlyItem } from "./rss-only";

const DAY = 86_400_000;
const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
type Lane = "intake" | "sweep";
interface Window {
  after: number | null;
  through: number;
  cursor: string;
}
interface Progress {
  intake: Window;
  sweep: Window;
  next: Lane;
  sweepComplete: boolean;
  nextSweepAt: number;
}

export interface ReviewAuthority {
  // Fresh source and canonical URL recheck for this exact catalog row, NOT
  // derived from a score, presentation list or a previous ledger outcome.
  current: PublicCatalogRow | null;
  authorizedUntil: number;
  rssOnly: ReadonlySet<string>;
}

export interface ReadingEvidence {
  assessment?: DiscoverCatalogArticle;
  proof?: {
    uploadedAt: number;
    outcome: string;
    article: WebExtractResponse;
  };
}

type Hold = "authority" | "quality" | "evidence" | "expired" | "unreadable" | "alias";
type Verdict = { status: Hold; until?: never } | { status: "eligible"; until: number };
type JournalRow = Verdict & { digest: string };
type Receipt = {
  lane: Lane;
  scanned: number;
  screenedOut: number;
  counts: Record<Verdict["status"], number>;
  exhaustedWindow: boolean;
};

export interface ReviewPorts {
  // A replay returns the historical aggregate receipt only. Replaying does
  // not extend an expiry and can never grant an entitlement.
  begin(delivery: string): Promise<
    { receipt: Receipt } | { generation: number; progress: Progress | null }
  >;
  read(window: Window, limit: number): Promise<PublicPage>;
  verify(ids: string[]): Promise<ReadonlyMap<string, ReviewAuthority>>;
  evidence(row: PublicCatalogRow): Promise<ReadingEvidence>;
  // Empty/missing evidence means "pending", not an infrastructure error.
  // Infrastructure errors throw; the cursor and receipt must not change.
  commit(request: {
    delivery: string; expectedGeneration: number; progress: Progress;
    rows: JournalRow[]; receipt: Receipt;
  }): Promise<"committed" | "conflict">;
}

function isCurrent(row: PublicCatalogRow, auth: ReviewAuthority | undefined, at: number) {
  const live = auth?.current;
  return !!(auth && live && Number.isSafeInteger(auth.authorizedUntil) && auth.authorizedUntil > at &&
    live.id === row.id && live.source_id === row.source_id &&
    live.canonical_url === row.canonical_url && live.source_domain === row.source_domain &&
    live.title === row.title && live.summary === row.summary && live.source_name === row.source_name &&
    live.published_at === row.published_at && live.author_name === row.author_name &&
    live.discovered_at === row.discovered_at && (!live.published_at || Date.parse(live.published_at) <= at) &&
    firstPartyArticle(live.canonical_url, live.source_domain) && !rssOnlyItem(live, auth.rssOnly));
}

export async function reviewReading(
  env: DiscoverEnv, row: PublicCatalogRow, auth: ReviewAuthority | undefined, evidence: ReadingEvidence,
  now = Date.now(),
): Promise<Verdict> {
  if (!auth || !isCurrent(row, auth, now)) return { status: "authority" };
  const { assessment, proof } = evidence;
  if (!assessment) return { status: "evidence" };
  if (assessment.id !== row.id || assessment.catalog_source_id !== row.source_id ||
      assessment.canonical_url !== row.canonical_url || assessment.source_domain !== row.source_domain ||
      !canReadLink(assessment, env)) return { status: "authority" };
  if (!assessment.jev_answers || !await matchesCatalogJevEvidence(row, assessment)) {
    return { status: "evidence" };
  }
  const assessedAt = Date.parse(assessment.jev_assessed_at || "");
  if (!Number.isFinite(assessedAt) || now < assessedAt || now - assessedAt >= 7 * DAY) {
    return { status: "expired" };
  }
  if (!await qualifiesForPublication(assessment)) return { status: "quality" };
  if (!proof) return { status: "evidence" };
  if (!Number.isSafeInteger(proof.uploadedAt) || !isFreshProof(new Date(proof.uploadedAt), now)) {
    return { status: "expired" };
  }
  if (!["saved", "cached"].includes(proof.outcome) || !validPublicText(proof.article, row.canonical_url)) {
    return { status: "unreadable" };
  }
  const until = Math.min(auth.authorizedUntil, assessedAt + 7 * DAY, proof.uploadedAt + READING_TTL);
  return { status: "eligible", until };
}

function startingProgress(now: number): Progress {
  const split = now - DAY;
  return {
    intake: { after: split, through: now, cursor: "" },
    sweep: { after: null, through: split, cursor: "" },
    next: "intake", sweepComplete: false, nextSweepAt: 0,
  };
}

// The watermark is the time of discovery, NOT publication. Freeze it until
// exhaustion; rows arriving with backdated timestamps are picked up by the
// next sweep, even if their UUID is below a previously committed page.
function nextPage(progress: Progress, lane: Lane, next: string, now: number): Progress {
  const old = progress[lane];
  const window = next ? { ...old, cursor: next }
    : lane === "intake" ? { after: old.through, through: Math.max(old.through, now), cursor: "" }
    : { ...old, cursor: "" };
  return {
    ...progress, [lane]: window, next: lane === "intake" ? "sweep" : "intake",
    sweepComplete: lane === "sweep" ? !next : progress.sweepComplete,
    // Catch up late, backdated inserts on the next bounded review cycle.
    // Advancing an intake watermark alone must not immediately reread history.
    nextSweepAt: lane === "sweep" && !next ? now + DAY / 4 : progress.nextSweepAt,
  };
}

function checkPage(page: PublicPage, window: Window, limit: number) {
  if (!Number.isInteger(page.scanned) || page.scanned < page.items.length || page.scanned > limit ||
      typeof page.next_cursor !== "string" || (page.next_cursor && (
        page.scanned !== limit || !UUID.test(page.next_cursor) || page.next_cursor <= window.cursor
      ))) throw new Error("invalid_inventory_checkpoint");
  let last = window.cursor;
  for (const item of page.items) {
    // PostgreSQL may emit microseconds beyond Date's millisecond precision.
    const fraction = /\.(\d+)/.exec(item.discovered_at)?.[1] ?? "";
    const leftover = Number(fraction.padEnd(6, "0").slice(3, 6)) / 1000;
    const observed = Date.parse(item.discovered_at) + leftover;
    if (!UUID.test(item.id) || !UUID.test(item.source_id) || item.id <= last ||
        (page.next_cursor && item.id > page.next_cursor) || !Number.isFinite(observed) ||
        observed > window.through || (window.after !== null && observed <= window.after)) {
      throw new Error("invalid_inventory_order");
    }
    last = item.id;
  }
}

/** Process at most one bounded batch. Never called from a reader request. */
export async function reviewInventoryBatch(
  env: DiscoverEnv, ports: ReviewPorts, delivery: string, budget: number,
  clock: () => number = Date.now,
): Promise<Receipt | null> {
  if (!Number.isSafeInteger(budget) || budget < 0 || budget > 64 || !UUID.test(delivery)) {
    throw new Error("invalid_inventory_request");
  }
  const start = await ports.begin(delivery);
  if ("receipt" in start) return start.receipt;
  if (!budget) return null;
  const now = clock();
  const progress = start.progress ? structuredClone(start.progress) : startingProgress(now);
  const { intake, sweep } = progress;
  if (!Number.isSafeInteger(now) || now <= 0 ||
      !["intake", "sweep"].includes(progress.next) || typeof progress.sweepComplete !== "boolean" ||
      [intake, sweep].some(w => !w || !Number.isSafeInteger(w.through) || w.through < 0 ||
        typeof w.cursor !== "string" || (w.cursor && !UUID.test(w.cursor))) ||
      !Number.isSafeInteger(intake.after) || intake.after === null || intake.after > intake.through || sweep.after !== null ||
      sweep.through > intake.after || (progress.sweepComplete && sweep.cursor) ||
      !Number.isSafeInteger(progress.nextSweepAt) || progress.nextSweepAt < 0) {
    throw new Error("invalid_inventory_progress");
  }
  if (intake.after === intake.through && now > intake.through) intake.through = now;
  if (progress.sweepComplete && now >= progress.nextSweepAt && intake.after > sweep.through) {
    sweep.through = intake.after;
    progress.sweepComplete = false;
  }
  const intakeReady = intake.through > intake.after;
  if (!intakeReady && progress.sweepComplete) return null;
  const lane = !intakeReady ? "sweep" : progress.sweepComplete ? "intake" : progress.next;
  const window = progress[lane];
  const page = await ports.read(window, budget);
  checkPage(page, window, budget);
  const next = nextPage(progress, lane, page.next_cursor, now);
  const receipts: Receipt = {
    lane, scanned: page.scanned, screenedOut: page.scanned - page.items.length,
    counts: { eligible: 0, authority: 0, quality: 0, expired: 0, evidence: 0, alias: 0, unreadable: 0 },
    exhaustedWindow: !page.next_cursor,
  };
  const auth = page.items.length ? await ports.verify(page.items.map(row => row.id)) : new Map<string, ReviewAuthority>();
  const seen = new Map<string, JournalRow>();
  for (const row of page.items) {
    const canonical = canonicalizeUrl(row.canonical_url);
    if (!canonical) { receipts.counts.authority++; continue; }
    const digest = readingDigest(canonical);
    const prior = seen.get(digest);
    if (prior) {
      // Avoid choosing between conflicting aliases in the same page.
      receipts.counts[prior.status]--;
      receipts.counts.alias += 2;
      seen.set(digest, { digest, status: "alias" });
      continue;
    }
    const scope = auth.get(row.id);
    const allowed = isCurrent(row, scope, clock());
    const verdict = allowed
      ? await reviewReading(env, row, scope, await ports.evidence(row), clock())
      : { status: "authority" as const };
    receipts.counts[verdict.status]++;
    seen.set(digest, { digest, ...verdict });
  }
  const rows = [...seen.values()];
  const committedAt = clock();
  for (const row of rows) {
    if (row.status === "eligible" && row.until <= committedAt) throw new Error("inventory_evidence_expired");
  }
  const committed = await ports.commit({
    delivery, expectedGeneration: start.generation, progress: next, rows, receipt: receipts,
  });
  if (committed !== "committed") throw new Error("inventory_checkpoint_changed");
  return receipts;
}

/**
 * Shadow materialization only. The journal is an index, not an access grant:
 * a later revocation, stale proof or changed canonical row wins immediately.
 * Consumers must not substitute a prior receipt or the daily selected list.
 */
export async function currentInventoryWindow(
  env: DiscoverEnv,
  candidates: readonly PublicCatalogRow[],
  ports: ProofReader,
  clock: () => number = Date.now,
): Promise<PublicCatalogRow[]> {
  const verified = await resolveCurrentWindow(env, candidates, ports, clock);
  const end = clock();
  return verified.filter(item => Number.isSafeInteger(end) && end > 0 && end < item.until).map(item => item.row);
}

async function resolveCurrentWindow(
  env: DiscoverEnv, candidates: readonly PublicCatalogRow[], ports: ProofReader, clock: () => number,
): Promise<Array<{ row: PublicCatalogRow; until: number }>> {
  if (candidates.length > 64) throw new Error("invalid_inventory_window");
  const keys = new Map<string, PublicCatalogRow | null>();
  for (const row of candidates) {
    const canonical = canonicalizeUrl(row.canonical_url);
    if (!canonical || !UUID.test(row.id) || !UUID.test(row.source_id)) continue;
    const digest = readingDigest(canonical);
    keys.set(digest, keys.has(digest) ? null : row);
  }
  if (!keys.size) return [];
  const stored = await ports.lookup([...keys.keys()]);
  const accepted: { row: PublicCatalogRow; until: number }[] = [];
  const at = clock();
  for (const [digest, row] of keys) {
    const hit = stored.get(digest);
    if (row && hit?.digest === digest && hit.status === "eligible" &&
        Number.isSafeInteger(hit.until) && hit.until > at) accepted.push({ row, until: hit.until });
  }
  if (!accepted.length) return [];
  const verified = await ports.verify(accepted.map(item => item.row.id));
  const checked: typeof accepted = [];
  for (const { row, until } of accepted) {
    const scope = verified.get(row.id);
    if (!isCurrent(row, scope, clock())) continue;
    const verdict = await reviewReading(env, row, scope, await ports.evidence(row), clock());
    if (verdict.status === "eligible") checked.push({ row, until: Math.min(until, verdict.until) });
  }
  return checked;
}

type ProofReader = Pick<ReviewPorts, "verify" | "evidence"> & {
  lookup(digests: string[]): Promise<ReadonlyMap<string, JournalRow>>;
};

/**
 * Shadow projection only. The caller obtains the ordered stable key window
 * from the currently approved public index, never from a reader's interests.
 * The stamp covers identity/alias resolution, source/editorial withdrawal,
 * authority/proof versions and the publication generation, not an intake run
 * number or an untrusted URL. No cross-request cache, role or fallback.
 *
 * Only the publication owner can implement the authority fence. A reader may
 * not mint a stamp, persist personal suppressions to it or infer authorization
 * from an earlier journal. One verified key cohort contains <=64 candidates;
 * all subsequent cohorts remain reachable via the owner's pinned keyset.
 * This is not the request handler. No R2 writes, model calls or new routes.
 */
export async function sealedInventoryWindow(
  env: DiscoverEnv, candidates: readonly PublicCatalogRow[], expectedStamp: string,
  ports: ProofReader & { authorityStamp(): Promise<string> },
  clock: () => number = Date.now,
): Promise<PublicCatalogRow[]> {
  if (candidates.length > 64) throw new Error("invalid_inventory_window");
  if (!/^[0-9a-f]{64}$/.test(expectedStamp) || (await ports.authorityStamp()) !== expectedStamp) {
    throw new Error("inventory_authority_changed");
  }
  const bounded = structuredClone(candidates);
  const verified = await resolveCurrentWindow(env, bounded, ports, clock);
  // A loss of the authority or a changed generation never projects a partial
  // answer. Check deadlines again after I/O at the end, not only at lookup.
  if ((await ports.authorityStamp()) !== expectedStamp) throw new Error("inventory_authority_changed");
  const at = clock();
  if (!Number.isSafeInteger(at) || at <= 0) throw new Error("invalid_inventory_clock");
  return verified.filter(item => at < item.until).map(item => item.row);
}
