/**
 * Automated, Resumable, Version-Gated 2-Pass Cloud Author Avatar Backfill Sweep.
 *
 * Re-enriches legacy null-avatar authors in the cloud with:
 *   - ZERO new Cron triggers (reuses the existing quarter-hour `scheduled()` tick — ADR-0296)
 *   - ZERO paid Firecrawl or AI spend (`disablePaidFallback: true` — ADR-0014 / ADR-0020)
 *   - ZERO-cost idle fast path (1 single R2 GET once `completed_version >= targetVersion`)
 *   - Automatic future re-heal whenever `AUTHOR_AVATAR_ENRICHMENT_VERSION` bumps
 *   - Strict per-tick enqueue, scan, and Cloudflare Worker subrequest budgets + R2 CAS lease
 *
 * Pass 1 (`discover_priority`): prioritizes live Discover authors from `PUBLISHED_READING_KEY`.
 * Pass 2 (`full_registry`): paginates `authors/by-key/` via resumable R2 cursor until exhausted.
 */

import {
  AUTHOR_AVATAR_ENRICHMENT_VERSION,
  AUTHOR_COMPOSITE_KEY_PREFIX,
  authorRegistryByCompositeKey,
  enqueueAuthorEnrichJob,
  hasHealableAvatarSignal,
  normalizeAuthorKeySlug,
  normalizeRegistryDomain,
  sanitizeAuthorDisplayName,
  type AuthorRegistryEnv,
  type AuthorRegistryRecord,
} from "./author-registry";
import { isEdgeCostKillSwitchActive, type CostGuardEnv } from "./cost-budget-guard";
import { PUBLISHED_READING_KEY } from "./public-reading";
import { rssOnly, rssOnlyOrigins } from "./rss-only";
import { isStagingEnvironment, type StagingIsolationEnv } from "./staging-r2-overlay";

export const AUTHOR_AVATAR_BACKFILL_STATE_KEY = "ops/author-avatar-backfill/v1/state.json" as const;
export const AUTHOR_AVATAR_BACKFILL_MAX_ENQUEUE_PER_TICK = 30 as const;
export const AUTHOR_AVATAR_BACKFILL_MAX_SCAN_PER_TICK = 120 as const;
export const AUTHOR_AVATAR_BACKFILL_MAX_SUBREQUESTS_PER_TICK = 150 as const;
export const AUTHOR_AVATAR_BACKFILL_LEASE_TTL_MS = 10 * 60 * 1000; // 10 min (< 15 min cron interval)

const MAX_LIST_PAGES_PER_TICK = 12;
const JSON_PUT_METADATA = { httpMetadata: { contentType: "application/json; charset=utf-8" } } as const;

const GENERIC_BYLINE_NAMES = new Set([
  "unknown",
  "anonymous",
  "admin",
  "author",
  "editor",
  "editors",
  "the editors",
  "staff",
  "editorial",
  "editorial board",
  "staff writer",
  "staff writers",
  "newsroom",
  "contributor",
  "contributors",
  "desk",
  "wire",
  "associated press",
  "reuters",
  "guest",
]);

const GENERIC_EDITORIAL_ROLE_RE =
  /\b(?:staff|editorial|editors|newsroom|desk|editorial\s+board|staff\s+writers?)\b/i;

const INSTITUTIONAL_PUBLICATION_TOKEN_RE =
  /\b(?:magazine|journal|review|press|media|news|podcast|radio|network|foundation|institute|association|chronicle|gazette|herald|tribune)\b/i;

const DOMAIN_SHAPED_NAME_RE = /^[a-z0-9-]+(?:\.[a-z0-9-]+)+$/i;

export type AuthorAvatarBackfillPhase = "discover_priority" | "full_registry" | "complete";

export interface AuthorAvatarBackfillState {
  target_version: number;
  phase: AuthorAvatarBackfillPhase;
  completed_version: number;
  cursor: string | null;
  discover_offset: number;
  scanned_count: number;
  enqueued_count: number;
  updated_at: string;
  lease_until_ms?: number | null;
  lease_token?: string | null;
}

export interface AuthorAvatarBackfillEnv
  extends AuthorRegistryEnv,
    CostGuardEnv,
    StagingIsolationEnv {}

export interface AuthorAvatarBackfillOptions {
  /** Override target version (defaults to `AUTHOR_AVATAR_ENRICHMENT_VERSION`; useful for version-bump tests). */
  targetVersion?: number;
  maxEnqueuePerTick?: number;
  maxScanPerTick?: number;
  maxSubrequestsPerTick?: number;
  leaseTtlMs?: number;
}

export interface AuthorAvatarBackfillTickResult {
  ran: boolean;
  reason:
    | "staging_disabled"
    | "cost_kill_switch_active"
    | "missing_bindings"
    | "already_completed"
    | "lease_held"
    | "lease_contention"
    | "tick_completed"
    | "sweep_completed"
    | "queue_error"
    | "r2_error";
  phase: AuthorAvatarBackfillPhase | null;
  target_version: number;
  completed_version: number;
  scanned_this_tick: number;
  enqueued_this_tick: number;
  subrequests_used: number;
  state: AuthorAvatarBackfillState | null;
}

interface DiscoverCandidate {
  mapKey: string;
  domain: string;
  slug: string;
  authorName: string;
  articleUrl: string | null;
  isMultiAuthorDomain: boolean;
}

interface PublishedReadingItemLike {
  content_kind?: string | null;
  source_domain?: string | null;
  canonical_url?: string | null;
  author_name?: string | null;
  source_name?: string | null;
}

function isValidHttpUrl(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const trimmed = value.trim();
  return trimmed.startsWith("http://") || trimmed.startsWith("https://");
}

function isPodcastDomain(cleanDomain: string): boolean {
  return cleanDomain === "podcasts.apple.com" || cleanDomain.endsWith(".podcasts.apple.com");
}

/**
 * Signal-driven filter excluding empty, domain-shaped, podcast, and generic editorial/publisher
 * bylines without hardcoding any publication domain list (AGENTS.md D9).
 */
export function isBackfillEligibleAuthorName(
  rawAuthorName: string | null | undefined,
  rawDomain: string | null | undefined,
  options: { isMultiAuthorDomain?: boolean; isPersonalSite?: boolean; sourceName?: string | null } = {}
): boolean {
  const cleanDomain = normalizeRegistryDomain(rawDomain);
  if (!cleanDomain || isPodcastDomain(cleanDomain)) return false;

  const trimmedRaw = (rawAuthorName || "").trim();
  const cleanName = (sanitizeAuthorDisplayName(trimmedRaw, cleanDomain) || trimmedRaw).trim();
  if (cleanName.length < 2) return false;
  if (DOMAIN_SHAPED_NAME_RE.test(cleanName)) return false;

  const lower = cleanName.toLowerCase();
  if (GENERIC_BYLINE_NAMES.has(lower)) return false;
  if (GENERIC_EDITORIAL_ROLE_RE.test(lower)) return false;

  const tokens = lower.split(/\s+/).filter(Boolean);
  const domCore = (cleanDomain.split(".")[0] || "").replace(/[^a-z0-9]/g, "");
  const compactName = lower.replace(/^the\s+/i, "").replace(/[^a-z0-9]/g, "");
  const normalizedWordTokens = tokens.map((tok) => tok.replace(/[^a-z0-9]/g, "")).filter(Boolean);

  // Single-token publication acronyms/brands (e.g. brand-only byline matching the domain core).
  if (tokens.length === 1 && domCore.length >= 2 && compactName === domCore) {
    return false;
  }

  // Exact compact masthead match (e.g. "The <Pub>" or multi-author masthead matching the domain core).
  const domCoreNoThe = domCore.replace(/^the(?=[a-z]{4,})/, "");
  const exactDomainMatch = compactName === domCore || (domCoreNoThe.length >= 4 && compactName === domCoreNoThe);
  if (domCore.length >= 3 && exactDomainMatch) {
    if (lower.startsWith("the ")) return false;
    if (INSTITUTIONAL_PUBLICATION_TOKEN_RE.test(lower)) return false;
    if (domCore.length >= 4 && options.isMultiAuthorDomain === true && options.isPersonalSite !== true) {
      return false;
    }
  }

  // Multi-word institutional masthead (requires an institutional token AND either a whole-word
  // match to the domain label or a >=5-char domain core match, never a 3-4 letter substring inside
  // a person's name like "John Smith"@mit.edu, "Devin Brooks"@dev.to, or "Ted Chiang"@ted.com).
  if (
    domCore.length >= 2 &&
    INSTITUTIONAL_PUBLICATION_TOKEN_RE.test(lower) &&
    (normalizedWordTokens.includes(domCore) || (domCore.length >= 5 && compactName.includes(domCore)))
  ) {
    return false;
  }

  // Explicit masthead match against the article's source_name on a multi-author domain.
  if (options.isMultiAuthorDomain === true && options.isPersonalSite !== true && options.sourceName) {
    const compactSource = options.sourceName
      .trim()
      .toLowerCase()
      .replace(/^the\s+/i, "")
      .replace(/[^a-z0-9]/g, "");
    if (compactSource.length >= 3 && compactName === compactSource) {
      return false;
    }
  }

  return true;
}

export function hasMirroredAuthorAvatar(
  record: Pick<AuthorRegistryRecord, "avatar_r2_key"> | null | undefined
): boolean {
  return typeof record?.avatar_r2_key === "string" && record.avatar_r2_key.trim().length > 0;
}

export function hasDiscoverableAvatarBackfillSignal(
  record: Partial<AuthorRegistryRecord>
): boolean {
  if (
    hasHealableAvatarSignal({
      domain: typeof record.domain === "string" ? record.domain : "",
      profile_url: record.profile_url ?? null,
      same_as: Array.isArray(record.same_as) ? record.same_as : [],
      cross_platform_evidence: record.cross_platform_evidence,
    })
  ) {
    return true;
  }
  if (Array.isArray(record.articles) && record.articles.length > 0) {
    return true;
  }
  const cleanDomain = normalizeRegistryDomain(record.domain);
  const slug = normalizeAuthorKeySlug(record.display_name || record.normalized_name);
  return Boolean(cleanDomain && slug);
}

/**
 * Determines whether a stored `authors/by-key/` record needs a free cloud avatar backfill
 * attempt for `targetVersion`. Never targets records with an existing R2-mirrored avatar,
 * identity conflicts, Substack RSS-only records, alias pointers, or records already stamped
 * at `>= targetVersion`.
 */
export function shouldBackfillAuthorRecord(
  raw: unknown,
  targetVersion: number = AUTHOR_AVATAR_ENRICHMENT_VERSION,
  learnedRssOnly?: ReadonlySet<string>,
  options: { isMultiAuthorDomain?: boolean } = {}
): raw is AuthorRegistryRecord {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return false;
  const candidate = raw as Partial<AuthorRegistryRecord> & { alias_of?: unknown };
  if (typeof candidate.alias_of === "string" && !candidate.display_name) return false;
  if (candidate.identity_conflict === true) return false;
  if (candidate.substack_rss_only === true) return false;

  const cleanDomain = normalizeRegistryDomain(candidate.domain);
  if (!cleanDomain || isPodcastDomain(cleanDomain)) return false;
  if (rssOnly(cleanDomain, learnedRssOnly)) return false;

  if (hasMirroredAuthorAvatar(candidate as Pick<AuthorRegistryRecord, "avatar_r2_key">)) {
    return false;
  }
  const currentVersion =
    typeof candidate.avatar_enrichment_version === "number" && Number.isFinite(candidate.avatar_enrichment_version)
      ? candidate.avatar_enrichment_version
      : 0;
  if (currentVersion >= targetVersion) {
    return false;
  }

  const displayName = (candidate.display_name || candidate.normalized_name || "").trim();
  const isPersonalSite = candidate.is_personal_site === true;
  const isMultiAuthorDomain = options.isMultiAuthorDomain ?? (candidate.is_personal_site === false);
  if (!isBackfillEligibleAuthorName(displayName, cleanDomain, { isMultiAuthorDomain, isPersonalSite })) {
    return false;
  }

  return hasDiscoverableAvatarBackfillSignal(candidate);
}

function firstArticleUrlFromRecord(record: Partial<AuthorRegistryRecord>): string | null {
  if (!Array.isArray(record.articles)) return null;
  for (const article of record.articles) {
    if (article && isValidHttpUrl(article.url)) {
      return article.url.trim();
    }
  }
  return null;
}

function parseBackfillState(raw: unknown): AuthorAvatarBackfillState | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  const phase = obj.phase;
  if (phase !== "discover_priority" && phase !== "full_registry" && phase !== "complete") {
    return null;
  }
  const targetVersion =
    typeof obj.target_version === "number" && Number.isInteger(obj.target_version) && obj.target_version >= 0
      ? obj.target_version
      : 0;
  const completedVersion =
    typeof obj.completed_version === "number" && Number.isInteger(obj.completed_version) && obj.completed_version >= 0
      ? obj.completed_version
      : 0;
  const discoverOffset =
    typeof obj.discover_offset === "number" && Number.isInteger(obj.discover_offset) && obj.discover_offset >= 0
      ? obj.discover_offset
      : 0;
  const scannedCount =
    typeof obj.scanned_count === "number" && Number.isFinite(obj.scanned_count) && obj.scanned_count >= 0
      ? Math.floor(obj.scanned_count)
      : 0;
  const enqueuedCount =
    typeof obj.enqueued_count === "number" && Number.isFinite(obj.enqueued_count) && obj.enqueued_count >= 0
      ? Math.floor(obj.enqueued_count)
      : 0;
  return {
    target_version: targetVersion,
    phase,
    completed_version: completedVersion,
    cursor: typeof obj.cursor === "string" && obj.cursor.length > 0 ? obj.cursor : null,
    discover_offset: discoverOffset,
    scanned_count: scannedCount,
    enqueued_count: enqueuedCount,
    updated_at: typeof obj.updated_at === "string" ? obj.updated_at : new Date(0).toISOString(),
    ...(typeof obj.lease_until_ms === "number" && Number.isFinite(obj.lease_until_ms)
      ? { lease_until_ms: obj.lease_until_ms }
      : {}),
    ...(typeof obj.lease_token === "string" && obj.lease_token.length > 0
      ? { lease_token: obj.lease_token }
      : {}),
  };
}

function stripLeaseFields(state: AuthorAvatarBackfillState): AuthorAvatarBackfillState {
  return {
    target_version: state.target_version,
    phase: state.phase,
    completed_version: state.completed_version,
    cursor: state.cursor,
    discover_offset: state.discover_offset,
    scanned_count: state.scanned_count,
    enqueued_count: state.enqueued_count,
    updated_at: state.updated_at,
  };
}

function createFreshSweepState(
  targetVersion: number,
  completedVersion: number,
  nowIso: string
): AuthorAvatarBackfillState {
  return {
    target_version: targetVersion,
    phase: "discover_priority",
    completed_version: completedVersion,
    cursor: null,
    discover_offset: 0,
    scanned_count: 0,
    enqueued_count: 0,
    updated_at: nowIso,
  };
}

function extractDiscoverPriorityCandidates(
  snapshot: unknown,
  learnedRssOnly: ReadonlySet<string>
): DiscoverCandidate[] {
  if (!snapshot || typeof snapshot !== "object" || Array.isArray(snapshot)) return [];
  const rawItems = (snapshot as { items?: unknown }).items;
  if (!Array.isArray(rawItems) || rawItems.length === 0) return [];

  // Count distinct normalized author slugs per domain so masthead-as-author entries on
  // multi-author publications are filtered strictly by signal, never hardcoded domains.
  const slugsByDomain = new Map<string, Set<string>>();
  for (const rawItem of rawItems) {
    if (!rawItem || typeof rawItem !== "object") continue;
    const item = rawItem as PublishedReadingItemLike;
    if (item.content_kind === "podcast_episode") continue;
    const cleanDomain =
      normalizeRegistryDomain(item.source_domain) || normalizeRegistryDomain(item.canonical_url);
    if (!cleanDomain || isPodcastDomain(cleanDomain)) continue;
    const rawName = typeof item.author_name === "string" ? item.author_name.trim() : "";
    const cleanName = sanitizeAuthorDisplayName(rawName, cleanDomain) || rawName;
    const slug = normalizeAuthorKeySlug(cleanName);
    if (!slug) continue;
    let set = slugsByDomain.get(cleanDomain);
    if (!set) {
      set = new Set<string>();
      slugsByDomain.set(cleanDomain, set);
    }
    set.add(slug);
  }

  const candidates: DiscoverCandidate[] = [];
  const seenKeys = new Set<string>();

  for (const rawItem of rawItems) {
    if (!rawItem || typeof rawItem !== "object") continue;
    const item = rawItem as PublishedReadingItemLike;
    if (item.content_kind === "podcast_episode") continue;

    const cleanDomain =
      normalizeRegistryDomain(item.source_domain) || normalizeRegistryDomain(item.canonical_url);
    if (!cleanDomain || isPodcastDomain(cleanDomain) || rssOnly(cleanDomain, learnedRssOnly)) {
      continue;
    }

    const rawName = typeof item.author_name === "string" ? item.author_name.trim() : "";
    const cleanName = (sanitizeAuthorDisplayName(rawName, cleanDomain) || rawName).trim();
    const isMultiAuthorDomain = (slugsByDomain.get(cleanDomain)?.size ?? 0) >= 2;
    if (
      !isBackfillEligibleAuthorName(cleanName, cleanDomain, {
        isMultiAuthorDomain,
        sourceName: item.source_name,
      })
    ) {
      continue;
    }

    const slug = normalizeAuthorKeySlug(cleanName);
    if (!slug) continue;
    const mapKey = `${cleanDomain}::${slug}`;
    if (seenKeys.has(mapKey)) continue;
    seenKeys.add(mapKey);

    candidates.push({
      mapKey,
      domain: cleanDomain,
      slug,
      authorName: cleanName,
      articleUrl: isValidHttpUrl(item.canonical_url) ? item.canonical_url.trim() : null,
      isMultiAuthorDomain,
    });
  }

  return candidates;
}

function parseDomainFromCompositeKey(compositeKey: string): string {
  if (!compositeKey.startsWith(AUTHOR_COMPOSITE_KEY_PREFIX) || !compositeKey.endsWith(".json")) {
    return "";
  }
  const body = compositeKey.slice(AUTHOR_COMPOSITE_KEY_PREFIX.length, -".json".length);
  const sep = body.indexOf("::");
  if (sep <= 0) return "";
  return normalizeRegistryDomain(body.slice(0, sep));
}

/**
 * Runs one bounded, resumable tick of the version-gated 2-pass cloud author avatar backfill sweep.
 * Safe to invoke from the existing `scheduled()` cron handler: strictly non-fatal, zero AI/Firecrawl
 * spend, single-GET idle fast path once `completed_version >= targetVersion`.
 */
export async function maybeRunAuthorAvatarBackfill(
  env: AuthorAvatarBackfillEnv | undefined,
  scheduledDate: Date = new Date(),
  ctx?: ExecutionContext,
  options: AuthorAvatarBackfillOptions = {}
): Promise<AuthorAvatarBackfillTickResult> {
  const targetVersion = options.targetVersion ?? AUTHOR_AVATAR_ENRICHMENT_VERSION;
  const maxEnqueuePerTick = Math.max(
    1,
    Math.min(AUTHOR_AVATAR_BACKFILL_MAX_ENQUEUE_PER_TICK, options.maxEnqueuePerTick ?? AUTHOR_AVATAR_BACKFILL_MAX_ENQUEUE_PER_TICK)
  );
  const maxScanPerTick = Math.max(
    1,
    Math.min(AUTHOR_AVATAR_BACKFILL_MAX_SCAN_PER_TICK, options.maxScanPerTick ?? AUTHOR_AVATAR_BACKFILL_MAX_SCAN_PER_TICK)
  );
  const maxSubrequestsPerTick = Math.max(
    10,
    Math.min(
      AUTHOR_AVATAR_BACKFILL_MAX_SUBREQUESTS_PER_TICK,
      options.maxSubrequestsPerTick ?? AUTHOR_AVATAR_BACKFILL_MAX_SUBREQUESTS_PER_TICK
    )
  );
  const leaseTtlMs = options.leaseTtlMs ?? AUTHOR_AVATAR_BACKFILL_LEASE_TTL_MS;

  if (!env || isStagingEnvironment(env)) {
    return {
      ran: false,
      reason: "staging_disabled",
      phase: null,
      target_version: targetVersion,
      completed_version: 0,
      scanned_this_tick: 0,
      enqueued_this_tick: 0,
      subrequests_used: 0,
      state: null,
    };
  }
  if (isEdgeCostKillSwitchActive(env)) {
    return {
      ran: false,
      reason: "cost_kill_switch_active",
      phase: null,
      target_version: targetVersion,
      completed_version: 0,
      scanned_this_tick: 0,
      enqueued_this_tick: 0,
      subrequests_used: 0,
      state: null,
    };
  }

  const bucket = env.CONTENT_BUCKET;
  const queue = env.IMPORT_QUEUE;
  if (
    !bucket ||
    !queue ||
    typeof bucket.get !== "function" ||
    typeof bucket.put !== "function" ||
    typeof bucket.list !== "function" ||
    typeof queue.send !== "function"
  ) {
    return {
      ran: false,
      reason: "missing_bindings",
      phase: null,
      target_version: targetVersion,
      completed_version: 0,
      scanned_this_tick: 0,
      enqueued_this_tick: 0,
      subrequests_used: 0,
      state: null,
    };
  }

  const nowMs = scheduledDate.getTime();
  const nowIso = new Date(nowMs).toISOString();
  let subrequestsUsed = 0;

  try {
    // 1. Zero-Cost Idle Fast Path: single R2 GET checks completion before any list/put/queue work.
    const stateObj = await bucket.get(AUTHOR_AVATAR_BACKFILL_STATE_KEY);
    subrequestsUsed += 1;

    const existingState = stateObj ? parseBackfillState(await stateObj.json().catch(() => null)) : null;

    if (existingState && existingState.completed_version >= targetVersion) {
      return {
        ran: false,
        reason: "already_completed",
        phase: existingState.phase,
        target_version: targetVersion,
        completed_version: existingState.completed_version,
        scanned_this_tick: 0,
        enqueued_this_tick: 0,
        subrequests_used: subrequestsUsed,
        state: stripLeaseFields(existingState),
      };
    }

    if (
      existingState &&
      typeof existingState.lease_until_ms === "number" &&
      existingState.lease_until_ms > nowMs
    ) {
      return {
        ran: false,
        reason: "lease_held",
        phase: existingState.phase,
        target_version: targetVersion,
        completed_version: existingState.completed_version,
        scanned_this_tick: 0,
        enqueued_this_tick: 0,
        subrequests_used: subrequestsUsed,
        state: stripLeaseFields(existingState),
      };
    }

    // Initialize or automatically restart when AUTHOR_AVATAR_ENRICHMENT_VERSION bumps.
    const workingState: AuthorAvatarBackfillState =
      !existingState || existingState.target_version < targetVersion || existingState.phase === "complete"
        ? createFreshSweepState(targetVersion, existingState?.completed_version ?? 0, nowIso)
        : stripLeaseFields(existingState);

    // 2. Claim short R2 CAS lease to prevent overlapping scheduled ticks from double-sweeping.
    const leaseToken = `${nowMs.toString(36)}-${crypto.randomUUID()}`;
    const leasedState: AuthorAvatarBackfillState = {
      ...workingState,
      updated_at: nowIso,
      lease_until_ms: nowMs + leaseTtlMs,
      lease_token: leaseToken,
    };
    const claimOptions: R2PutOptions = {
      ...JSON_PUT_METADATA,
      ...(stateObj?.etag
        ? { onlyIf: { etagMatches: stateObj.etag } }
        : !stateObj
          ? { onlyIf: { etagDoesNotMatch: "*" } }
          : {}),
    };
    const claimedObj = await bucket.put(
      AUTHOR_AVATAR_BACKFILL_STATE_KEY,
      JSON.stringify(leasedState),
      claimOptions
    );
    subrequestsUsed += 1;
    if (claimedObj === null) {
      return {
        ran: false,
        reason: "lease_contention",
        phase: workingState.phase,
        target_version: targetVersion,
        completed_version: workingState.completed_version,
        scanned_this_tick: 0,
        enqueued_this_tick: 0,
        subrequests_used: subrequestsUsed,
        state: workingState,
      };
    }
    const claimedEtag =
      claimedObj && typeof claimedObj === "object" && "etag" in claimedObj && typeof claimedObj.etag === "string"
        ? claimedObj.etag
        : null;

    let scannedThisTick = 0;
    let enqueuedThisTick = 0;
    let queueErrorEncountered = false;
    const backfillReason = `avatar_backfill_v${targetVersion}`;
    const enqueuedThisTickIds = new Set<string>();

    // Reserve 1 subrequest for the final state persistence PUT.
    const loopSubrequestLimit = maxSubrequestsPerTick - 1;
    let learnedRssOnly: ReadonlySet<string> = new Set();
    try {
      learnedRssOnly = await rssOnlyOrigins(bucket);
      subrequestsUsed += 1;
    } catch {
      learnedRssOnly = new Set();
    }

    const enqueueCandidate = async (params: {
      authorId?: string;
      domain: string;
      authorName: string;
      articleUrl?: string | null;
      profileUrl?: string | null;
      feedUrl?: string | null;
      backfillPhase: "discover_priority" | "full_registry";
    }): Promise<"enqueued" | "dedup_skipped" | "failed"> => {
      const dedupeIdentity = params.authorId
        ? `id:${params.authorId.toLowerCase()}`
        : `key:${params.domain}::${normalizeAuthorKeySlug(params.authorName)}`;
      if (enqueuedThisTickIds.has(dedupeIdentity)) return "dedup_skipped";

      const enq = await enqueueAuthorEnrichJob(
        env,
        {
          authorId: params.authorId,
          domain: params.domain,
          authorName: params.authorName,
          articleUrl: params.articleUrl ?? null,
          profileUrl: params.profileUrl ?? null,
          feedUrl: params.feedUrl ?? null,
          trigger: "avatar_backfill",
          reason: backfillReason,
          backfillPhase: params.backfillPhase,
          disablePaidFallback: true,
        },
        ctx
      );
      // enqueueAuthorEnrichJob does 1 dedup GET; on enqueue it adds 1 queue send + 1 dedup PUT.
      subrequestsUsed += enq.enqueued ? 3 : enq.reason === "dedup_cooldown" ? 1 : 2;
      if (enq.enqueued) {
        enqueuedThisTickIds.add(dedupeIdentity);
        enqueuedThisTick += 1;
        workingState.enqueued_count += 1;
        return "enqueued";
      }
      if (enq.reason === "dedup_cooldown") {
        enqueuedThisTickIds.add(dedupeIdentity);
        return "dedup_skipped";
      }
      return "failed";
    };

    try {
      // ======================================================================
      // Pass 1: Live Discover Authors First (`phase: "discover_priority"`)
      // ======================================================================
      let runPass2Immediately = false;
      if (workingState.phase === "discover_priority") {
        let discoverCandidates: DiscoverCandidate[] = [];
        if (subrequestsUsed + 1 <= loopSubrequestLimit) {
          // Do NOT swallow transient R2 read errors as missing: let outer catch abort cleanly
          // and release the lease without skipping Pass 1.
          const publishedObj = await bucket.get(PUBLISHED_READING_KEY);
          subrequestsUsed += 1;
          if (publishedObj) {
            const parsedPublished = await publishedObj.json().catch(() => null);
            discoverCandidates = extractDiscoverPriorityCandidates(parsedPublished, learnedRssOnly);
          }
        }

        if (discoverCandidates.length === 0) {
          workingState.phase = "full_registry";
          workingState.discover_offset = 0;
          workingState.cursor = null;
          runPass2Immediately = true;
        } else {
          let offset = Math.max(0, workingState.discover_offset);
          while (offset < discoverCandidates.length) {
            // Worst-case cost for 1 Discover author check: 1 R2 GET + 3 enqueue ops = 4 subrequests.
            if (
              enqueuedThisTick >= maxEnqueuePerTick ||
              scannedThisTick >= maxScanPerTick ||
              subrequestsUsed + 4 > loopSubrequestLimit
            ) {
              break;
            }
            const cand = discoverCandidates[offset];
            const compositeKey = authorRegistryByCompositeKey(cand.domain, cand.authorName);
            // Transient R2 read errors abort cleanly via finally/catch without advancing discover_offset.
            const recordObj = await bucket.get(compositeKey);
            subrequestsUsed += 1;

            if (!recordObj) {
              // Missing registry record for a live Discover author -> enqueue free creation + portrait heal.
              const outcome = await enqueueCandidate({
                domain: cand.domain,
                authorName: cand.authorName,
                articleUrl: cand.articleUrl,
                backfillPhase: "discover_priority",
              });
              if (outcome === "failed") {
                queueErrorEncountered = true;
                break;
              }
            } else {
              const parsedRecord = await recordObj.json().catch(() => null);
              if (
                shouldBackfillAuthorRecord(parsedRecord, targetVersion, learnedRssOnly, {
                  isMultiAuthorDomain: cand.isMultiAuthorDomain,
                })
              ) {
                const outcome = await enqueueCandidate({
                  authorId: parsedRecord.author_id,
                  domain: normalizeRegistryDomain(parsedRecord.domain) || cand.domain,
                  authorName: (parsedRecord.display_name || cand.authorName).trim(),
                  articleUrl: cand.articleUrl || firstArticleUrlFromRecord(parsedRecord),
                  profileUrl: parsedRecord.profile_url ?? null,
                  feedUrl: parsedRecord.feed_url ?? null,
                  backfillPhase: "discover_priority",
                });
                if (outcome === "failed") {
                  queueErrorEncountered = true;
                  break;
                }
              }
            }
            scannedThisTick += 1;
            workingState.scanned_count += 1;
            offset += 1;
            workingState.discover_offset = offset;
          }

          if (!queueErrorEncountered && offset >= discoverCandidates.length) {
            workingState.phase = "full_registry";
            workingState.cursor = null;
          }
        }
      }

      // ======================================================================
      // Pass 2: Full R2 `authors/by-key/` Sweep (`phase: "full_registry"`)
      // ======================================================================
      if (!queueErrorEncountered && workingState.phase === "full_registry" && (runPass2Immediately || existingState?.phase === "full_registry")) {
        for (let pageIdx = 0; pageIdx < MAX_LIST_PAGES_PER_TICK; pageIdx += 1) {
          const remainingEnqueue = maxEnqueuePerTick - enqueuedThisTick;
          const remainingScan = maxScanPerTick - scannedThisTick;
          const remainingSubreqs = loopSubrequestLimit - subrequestsUsed;
          // 1 subrequest for `bucket.list()`, plus worst-case 4 subrequests per returned key (1 GET + 3 enqueue ops).
          const maxKeysBySubreqs = Math.floor((remainingSubreqs - 1) / 4);
          const pageLimit = Math.min(remainingScan, remainingEnqueue, maxKeysBySubreqs);
          if (pageLimit <= 0) {
            break;
          }

          const page = await bucket.list({
            prefix: AUTHOR_COMPOSITE_KEY_PREFIX,
            ...(workingState.cursor ? { cursor: workingState.cursor } : {}),
            limit: pageLimit,
          });
          subrequestsUsed += 1;

          const objects = Array.isArray(page?.objects) ? page.objects : [];
          let processedAllOnPage = true;

          for (const entry of objects) {
            // Defensive safety bound in case a custom R2 mock returns more objects than `limit`.
            if (
              enqueuedThisTick >= maxEnqueuePerTick ||
              scannedThisTick >= maxScanPerTick ||
              subrequestsUsed + 4 > loopSubrequestLimit
            ) {
              processedAllOnPage = false;
              break;
            }
            const key = entry?.key || "";
            if (!key.startsWith(AUTHOR_COMPOSITE_KEY_PREFIX) || !key.endsWith(".json")) {
              continue;
            }
            if (key.endsWith("::__site__.json")) {
              continue;
            }
            const keyDomain = parseDomainFromCompositeKey(key);
            if (!keyDomain || isPodcastDomain(keyDomain) || rssOnly(keyDomain, learnedRssOnly)) {
              continue;
            }

            // Transient R2 read errors abort cleanly via finally/catch without advancing cursor.
            const recordObj = await bucket.get(key);
            subrequestsUsed += 1;
            if (!recordObj) {
              scannedThisTick += 1;
              workingState.scanned_count += 1;
              continue;
            }

            const parsedRecord = await recordObj.json().catch(() => null);
            if (!shouldBackfillAuthorRecord(parsedRecord, targetVersion, learnedRssOnly)) {
              scannedThisTick += 1;
              workingState.scanned_count += 1;
              continue;
            }

            const cleanDomain = normalizeRegistryDomain(parsedRecord.domain) || keyDomain;
            const cleanName = (parsedRecord.display_name || parsedRecord.normalized_name || "").trim();
            if (!cleanDomain || !cleanName) {
              scannedThisTick += 1;
              workingState.scanned_count += 1;
              continue;
            }

            const outcome = await enqueueCandidate({
              authorId: parsedRecord.author_id,
              domain: cleanDomain,
              authorName: cleanName,
              articleUrl: firstArticleUrlFromRecord(parsedRecord),
              profileUrl: parsedRecord.profile_url ?? null,
              feedUrl: parsedRecord.feed_url ?? null,
              backfillPhase: "full_registry",
            });
            if (outcome === "failed") {
              processedAllOnPage = false;
              queueErrorEncountered = true;
              break;
            }
            scannedThisTick += 1;
            workingState.scanned_count += 1;
          }

          if (!processedAllOnPage) {
            break;
          }
          if (page?.truncated === true && typeof page.cursor === "string" && page.cursor.length > 0) {
            workingState.cursor = page.cursor;
          } else {
            workingState.phase = "complete";
            workingState.completed_version = targetVersion;
            workingState.cursor = null;
            break;
          }
        }
      }
    } finally {
      // Persist durable progress and release the short lease.
      workingState.updated_at = nowIso;
      const finalState: AuthorAvatarBackfillState = stripLeaseFields(workingState);
      const putOpts: R2PutOptions = claimedEtag
        ? { ...JSON_PUT_METADATA, onlyIf: { etagMatches: claimedEtag } }
        : JSON_PUT_METADATA;
      await bucket.put(AUTHOR_AVATAR_BACKFILL_STATE_KEY, JSON.stringify(finalState), putOpts).catch(() => null);
      subrequestsUsed += 1;
    }

    const persistedState = stripLeaseFields(workingState);
    return {
      ran: !queueErrorEncountered || enqueuedThisTick > 0,
      reason: queueErrorEncountered
        ? "queue_error"
        : persistedState.phase === "complete"
          ? "sweep_completed"
          : "tick_completed",
      phase: persistedState.phase,
      target_version: targetVersion,
      completed_version: persistedState.completed_version,
      scanned_this_tick: scannedThisTick,
      enqueued_this_tick: enqueuedThisTick,
      subrequests_used: subrequestsUsed,
      state: persistedState,
    };
  } catch {
    return {
      ran: false,
      reason: "r2_error",
      phase: null,
      target_version: targetVersion,
      completed_version: 0,
      scanned_this_tick: 0,
      enqueued_this_tick: 0,
      subrequests_used: subrequestsUsed,
      state: null,
    };
  }
}
