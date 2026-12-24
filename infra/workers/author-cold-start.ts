import { authorDelay, boundedAuthorFetch, withAuthorBudget } from "./author-budget";
import { parseHTML } from "linkedom/worker";

import {
  AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS,
  computeCompositeAuthorId,
  enqueueAuthorEnrichJob,
  lookupAuthorRegistry,
  type AuthorRegistryEnv,
} from "./author-registry";
import {
  fetchDjangoWithCapacityFallback,
  getDjangoContainerStub,
  isUpstreamTimeoutError,
  selectWorkflowDjangoContainerPool,
} from "./django-container";
import { sanitizeAuthorDisplayName } from "./author-hygiene";
import { countEditorialBibliographyWorks, namesConflict } from "./authors";
import {
  fetchDiscoverCatalogSourceDirectory,
  type DiscoverCatalogSourceDirectoryEntry,
} from "./discover-catalog-sync";
import {
  areAllPublicationBoilerplateAuthors,
  extractNearH1AuthorLinks,
  isPublicationDeskOrBoilerplateAuthor,
} from "./extract";
import { parseCanonicalFeed, resolveFeedUrl } from "./feed-parser";
import { sha256Hex } from "./r2-cache";
import { validateSafePublicHttpUrl } from "./url-safety";

export const AUTHOR_COLD_START_MANIFEST_PREFIX = "authors/cold-start/v1/";
export const AUTHOR_COLD_START_TARGET = 1000;
export const AUTHOR_COLD_START_QUOTAS = {
  traditional_media: 350,
  substack: 250,
  medium: 200,
  independent_blog: 150,
  x_articles: 50,
} as const;

const CATEGORY_ORDER = [
  "traditional_media",
  "substack",
  "medium",
  "independent_blog",
  "x_articles",
] as const;

type ColdStartCategory = (typeof CATEGORY_ORDER)[number];

const COLD_START_INCOMPLETE_REVALIDATE_DELAY_SECONDS = 30 * 60;

type ColdStartEnrichJob = Parameters<typeof enqueueAuthorEnrichJob>[1];

interface PendingRevalidation {
  job: ColdStartEnrichJob;
  due_ms: number;
}

async function sendRevalidation(env: AuthorRegistryEnv | undefined, pending: PendingRevalidation) {
  // Only the original dispatch owns the initial cost-dedup key. A delayed
  // send must not overwrite it or retry an accepted send on a dedup write fault.
  const delaySeconds = Math.max(0, Math.ceil((pending.due_ms - Date.now()) / 1000));
  return enqueueAuthorEnrichJob({ IMPORT_QUEUE: env?.IMPORT_QUEUE }, {
    ...pending.job,
    trigger: "incomplete_revalidate",
    disablePaidFallback: true,
    forceRefresh: false,
    bypassDedup: true,
    delaySeconds,
  });
}

export async function enqueueColdStartInitialAndRevalidate(
  env: AuthorRegistryEnv | undefined,
  job: ColdStartEnrichJob
): Promise<Awaited<ReturnType<typeof enqueueAuthorEnrichJob>> & {
  revalidationFailed?: boolean;
  pendingRevalidation?: PendingRevalidation;
}> {
  const queued = await enqueueAuthorEnrichJob(env, job);
  if (!queued.enqueued) return queued;
  const pending = { job, due_ms: Date.now() + COLD_START_INCOMPLETE_REVALIDATE_DELAY_SECONDS * 1000 };
  let revalidation = await sendRevalidation(env, pending);
  if (!revalidation.enqueued && env?.CONTENT_BUCKET) {
    revalidation = await sendRevalidation(env, pending);
  }
  return revalidation.enqueued
    ? queued
    : { ...queued, revalidationFailed: true, pendingRevalidation: pending, reason: "incomplete_revalidate_enqueue_failed" };
}

type FetchLike = typeof fetch;

export interface ColdStartRunOptions {
  maxSelections?: number;
  catalogLimit?: number;
  substackMaxCategories?: number;
  substackMaxPagesPerCategory?: number;
  substackMinIntervalMs?: number;
  includeSubstack?: boolean;
  includeSubstackReads?: boolean;
  substackReadsMaxEntries?: number;
  includeMedium?: boolean;
  includeMediumEditorial?: boolean;
  mediumEditorialMaxTags?: number;
  includeTraditionalSitemaps?: boolean;
  traditionalMaxProfilesPerSource?: number;
  traditionalMinIntervalMs?: number;
  includeFlipboard?: boolean;
  flipboardMaxArticles?: number;
  includeBlueskyStarterPacks?: boolean;
  blueskyMaxEntries?: number;
  includeXWorkMind?: boolean;
  xworkmindMaxEntriesPerSort?: number;
  includeHackerBlogPosts?: boolean;
  hackerBlogPostsMaxEntries?: number;
  hackerBlogPostsMinIntervalMs?: number;
  includeBlogroll?: boolean;
  blogrollMaxEntries?: number;
  includeLongreads?: boolean;
  longreadsMaxArticles?: number;
  includeAlDaily?: boolean;
  alDailyMaxArticles?: number;
  includeKagiSmallWeb?: boolean;
  kagiMaxEntries?: number;
  kagiMaxAuthors?: number;
  mediumMaxTags?: number;
  mediumMinIntervalMs?: number;
  mediumMaxDurationMs?: number;
  quotas?: Partial<Record<string, number>>;
}

export interface AuthorColdStartQueueMessage {
  kind: "author_cold_start";
  runId: string;
  requestedAt: string;
  options?: ColdStartRunOptions;
}

interface ColdStartRunStatus {
  schema_version: 1;
  run_id: string;
  state: "queued" | "running" | "completed" | "failed";
  requested_at: string;
  started_at?: string;
  completed_at?: string;
  failed_at?: string;
  error?: string;
  selected_count?: number;
  queued_count?: number;
  manifest_key?: string;
  revalidations_recovered?: number;
}

function coldStartRunStatusKey(runId: string): string {
  return `${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/${runId}.status.json`;
}

async function writeColdStartRunStatus(bucket: R2Bucket | undefined, status: ColdStartRunStatus): Promise<void> {
  if (!bucket) return;
  await bucket.put(coldStartRunStatusKey(status.run_id), JSON.stringify(status), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
  });
}

/**
 * Maximum wall-clock a cold-start run may execute before its `running` receipt is
 * considered abandoned and reclaimable. Generous versus the bounded selection budget.
 */
const COLD_START_CLAIM_TTL_MS = 45 * 60 * 1000;

function coldStartClaimWriteOptions(priorObject: R2ObjectBody | null): R2PutOptions {
  const etag = priorObject?.etag || priorObject?.httpEtag?.replace(/^W\//, "");
  return {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    // Same task-claim primitive as discover-metadata/jev: If-None-Match:* create-if-absent,
    // etagMatches CAS for reclaiming a stale/failed receipt. Test doubles without ETags fall
    // back to an unconditional write; production R2 always exposes an ETag.
    onlyIf: etag ? { etagMatches: etag } : priorObject ? undefined : new Headers({ "if-none-match": "*" }),
  };
}

export type ColdStartClaimOutcome = "claimed" | "already_completed" | "owned_by_other" | "no_bucket";

/**
 * Atomically claim exclusive execution of one runId. The R2 receipt is NOT treated as a
 * distributed lock by inspection alone: the claim is a conditional write, so exactly one
 * concurrent delivery can win create-if-absent or stale-receipt CAS. Reclaim is allowed
 * only when the prior receipt is `failed` or its `running` state is older than the claim
 * TTL — a fresh `running` receipt means another delivery actively owns the run.
 */
export async function claimColdStartRun(
  bucket: R2Bucket | undefined,
  runId: string,
  requestedAt: string
): Promise<ColdStartClaimOutcome> {
  if (!bucket) return "no_bucket";
  // Only a failed conditional write proves another writer won. Unavailable
  // storage or an unreadable receipt must preserve the delivery for retry.
  const priorObject = await bucket.get(coldStartRunStatusKey(runId));
  const prior = priorObject ? ((await priorObject.json()) as ColdStartRunStatus) : null;
  if (prior?.state === "completed") return "already_completed";
  if (prior?.state === "running") {
    const started = Date.parse(prior.started_at || prior.requested_at || "");
    const fresh = Number.isFinite(started) && Date.now() - started < COLD_START_CLAIM_TTL_MS;
    if (fresh) return "owned_by_other";
  }
  // `queued` is the dispatcher's own pre-dispatch receipt (not a competing processor's
  // claim) and `failed` means the prior attempt terminated: both are CAS-claimable below.
  const claimed: ColdStartRunStatus = {
    schema_version: 1,
    run_id: runId,
    state: "running",
    requested_at: requestedAt,
    started_at: new Date().toISOString(),
  };
  const result = await bucket.put(
    coldStartRunStatusKey(runId),
    JSON.stringify(claimed),
    coldStartClaimWriteOptions(priorObject)
  );
  return result === null ? "owned_by_other" : "claimed";
}


interface SubstackPerson {
  id?: unknown;
  user_id?: unknown;
  name?: unknown;
  handle?: unknown;
  owner?: boolean;
}

interface SubstackPublication {
  name?: unknown;
  copyright?: unknown;
  base_url?: unknown;
  hostname?: unknown;
  subdomain?: unknown;
  contributors?: SubstackPerson[];
  primary_user_id?: unknown;
  author_id?: unknown;
  user_id?: unknown;
}

interface SubstackLeaderboardItem {
  publication?: SubstackPublication;
  user?: SubstackPerson;
}

interface SubstackCategory {
  id?: unknown;
  slug?: unknown;
  name?: unknown;
  rank?: unknown;
  deprecated?: boolean;
  leaderboard_enabled?: boolean;
}

interface SubstackLeaderboardPayload {
  items?: SubstackLeaderboardItem[];
  more?: boolean;
}

interface CatalogEvidence {
  canonical_url: string;
  title?: string;
  source_feed_url?: string | null;
  source_category?: string | null;
  content_kind?: string | null;
  source_name?: string | null;
  published_at?: string | null;
  discovered_at?: string | null;
}

interface CatalogCandidate {
  seed_key: string;
  author_name: string;
  author_slug: string;
  primary_domain: string;
  categories?: string[];
  distinct_article_count: number;
  independent_source_count: number;
  latest_published_at?: string | null;
  evidence?: CatalogEvidence[];
}

interface CatalogCandidatesResponse {
  generated_at: string;
  candidate_count: number;
  category_counts?: Record<string, number>;
  candidates?: CatalogCandidate[];
  source_category_by_domain?: Record<string, string>;
}

export interface ColdStartEvidence {
  kind: "catalog_article" | "substack_leaderboard" | "author_feed" | "author_profile" | "author_archive" | "xworkmind_article" | "curated_blog_ranking" | "curated_blog_directory" | "curated_article_recommendation";
  url: string;
  title?: string | null;
  source_name?: string | null;
  source_category?: string | null;
  original_rank?: number | null;
  topic?: string | null;
  observed_at?: string | null;
  canonical_url?: string | null;
  source_feed_url?: string | null;
  content_kind?: string | null;
}

export interface ColdStartCandidate {
  seed_key: string;
  author_name: string;
  primary_domain: string;
  primary_category: ColdStartCategory | "uncategorized";
  discovery_channel: string;
  article_url?: string | null;
  profile_url?: string | null;
  homepage_url?: string | null;
  feed_url?: string | null;
  handle?: string | null;
  original_rank?: number | null;
  topic?: string | null;
  observed_at?: string | null;
  evidence: ColdStartEvidence[];
  input_priority: number;
}

export interface ColdStartCandidateRejection {
  seed_key: string;
  author_name: string;
  primary_domain: string;
  reason: string;
  discovery_channel: string;
}

export interface ColdStartSelectionResult {
  selected: ColdStartCandidate[];
  remaining: ColdStartCandidate[];
  rejected: ColdStartCandidateRejection[];
  quota_counts: Record<string, number>;
  initial_quota_counts: Record<string, number>;
  eligible_supply_counts: Record<string, number>;
  quota_targets: Record<string, number>;
  redistributed_count: number;
}

export interface ColdStartManifestEntry extends ColdStartCandidate {
  state:
    | "admitted_existing_registry"
    | "already_registered_incomplete"
    | "queued"
    | "queue_failed"
    | "rejected";
  canonical_author_id?: string | null;
  matched_by?: string | null;
  queue_reason?: string | null;
  pending_revalidation?: PendingRevalidation;
  idempotency_key?: string | null;
  rejection_reason?: string | null;
  identity_verification_state?: "verified_existing" | "incomplete_existing" | "queued_for_verification" | "rejected" | "queue_failed" | null;
  missing_fields?: string[];
}

export interface ColdStartChannelCoverage {
  category: ColdStartCategory | "cross_platform";
  channel: string;
  status: "active" | "active_recall_only" | "coverage_gap";
  candidate_count: number;
  detail: string;
  evidence_url?: string | null;
}

export interface ColdStartManifest {
  schema_version: 1;
  run_id: string;
  generated_at: string;
  target_total: number;
  quota_targets: Record<string, number>;
  max_selections: number;
  candidate_count: number;
  selected_count: number;
  queued_count: number;
  admitted_existing_count: number;
  already_registered_incomplete_count: number;
  queue_failed_count: number;
  rejected_count: number;
  deduplicated_registered_author_count: number;
  deduplicated_seed_author_count: number;
  deduplicated_candidate_count: number;
  verification_pending_count: number;
  cross_platform_candidate_count: number;
  category_counts: Record<string, number>;
  quota_counts: Record<string, number>;
  initial_quota_counts: Record<string, number>;
  eligible_supply_counts: Record<string, number>;
  quota_gaps: Record<string, number>;
  supply_quota_gaps: Record<string, number>;
  redistributed_count: number;
  input_counts: Record<string, number>;
  ledger_candidate_counts?: Record<string, number>;
  input_errors: string[];
  channel_coverage: ColdStartChannelCoverage[];
  api_request_counts: Record<string, number>;
  source_duration_ms: Record<string, number>;
  estimated_paid_cost_usd: 0;
  entries: ColdStartManifestEntry[];
  rejected_candidates: ColdStartCandidateRejection[];
}

function buildColdStartChannelCoverage(
  inputCounts: Record<string, number>,
  inputErrors: readonly string[]
): ColdStartChannelCoverage[] {
  const active = (
    category: ColdStartChannelCoverage["category"],
    channel: string,
    countKey: string,
    detail: string,
    status: ColdStartChannelCoverage["status"] = "active"
  ): ColdStartChannelCoverage => ({
    category,
    channel,
    status,
    candidate_count: inputCounts[countKey] || 0,
    detail: inputErrors.some((error) => error.startsWith(`${countKey}:`)) ? `${detail}; latest harvest reported errors` : detail,
  });
  return [
    active("traditional_media", "bluesky_starter_packs", "bluesky_starter_packs", "Verified media creator starter packs"),
    active("traditional_media", "flipboard_editorial_picks", "flipboard", "Flipboard editorial RSS with original-article byline verification"),
    active("traditional_media", "media_official_author_directories", "traditional_media_sitemaps", "Official author/contributor sitemaps for Condé titles, Noema, and The Athletic"),
    {
      category: "traditional_media",
      channel: "reuters_official_author_sitemap",
      status: "coverage_gap",
      candidate_count: 0,
      detail: "Reuters robots.txt discloses an author sitemap but explicitly prohibits automated collection without prior written consent; not harvested.",
      evidence_url: "https://www.reuters.com/robots.txt",
    },
    {
      category: "traditional_media",
      channel: "journalism_awards",
      status: "coverage_gap",
      candidate_count: 0,
      detail: "Pulitzer pages currently reject automated reads and OJA pages do not expose consistent machine-readable natural-person bylines; no compliant structured channel verified.",
      evidence_url: "https://journalismawards.org/",
    },
    active("substack", "substack_bestsellers_and_rising", "substack_leaderboard", "Official Substack leaderboard paid/trending natural-person owner evidence"),
    active("substack", "substack_reads_official_curation", "substack_reads", "Official Substack Post/Reads curation with original article verification"),
    active("medium", "medium_editorial_curation", "medium_editorial_curation", "Selected by Medium and Popular This Week sections on official Medium topic pages"),
    active("medium", "medium_tag_rss", "medium_tag_rss", "Medium public tag RSS recall; this is top/tag recall, not proof of official editorial selection", "active_recall_only"),
    {
      category: "medium",
      channel: "medium_staff_picks_list",
      status: "coverage_gap",
      candidate_count: 0,
      detail: "The Staff Picks catalog/list page currently rejects automated reads; Selected by Medium and Popular This Week remain active official topic-page channels.",
      evidence_url: "https://medium.com/@MediumStaff/list/staff-picks-c7bc6e1ee00f",
    },
    active("independent_blog", "hacker_blog_posts_personal_ranking", "hacker_blog_posts", "Hacker Blog Posts personal-blog ranking"),
    active("independent_blog", "kagi_small_web_feed", "kagi_small_web", "Kagi Small Web Atom feed"),
    active("independent_blog", "blogroll_curated_directory", "blogroll", "Ye Olde Blogroll with site-feed exact-author verification"),
    active("independent_blog", "longreads_editors_picks", "longreads", "Longreads editorial recommendations with original-article byline verification"),
    active("independent_blog", "al_daily_editors_picks", "al_daily", "Arts & Letters Daily editorial recommendations with original-article byline verification"),
    active("x_articles", "xworkmind_article_rankings", "xworkmind", "Curated X long-form ranking evidence, verified again through FxTwitter article objects"),
    {
      category: "cross_platform",
      channel: "linkedin_author_articles",
      status: "coverage_gap",
      candidate_count: 0,
      detail: "No compliant free machine-readable LinkedIn author-article channel verified; LinkedIn is therefore a declared coverage gap rather than a scraped source.",
      evidence_url: "https://www.linkedin.com/",
    },
  ];
}

function normalizeNameKey(name: string): string {
  return name.trim().toLowerCase().replace(/\s+/g, " ");
}

function normalizeHost(raw: string | null | undefined): string {
  const clean = (raw || "").trim().toLowerCase().replace(/^www\./, "").replace(/\/+$/, "");
  if (!clean) return "";
  if (clean.includes("://")) {
    try {
      return new URL(clean).hostname.toLowerCase().replace(/^www\./, "");
    } catch {
      return "";
    }
  }
  return clean;
}

function looksLikeNaturalPersonName(name: string): boolean {
  const clean = name.trim().replace(/\s+/g, " ");
  if (!clean || clean.length < 3) return false;
  if (/[|@#*_=+\[\]{}<>]/.test(clean)) return false;
  const tokens = clean.split(" ");
  if (tokens.length < 2 || tokens.length > 5) return false;
  return tokens.every((token) => /^[\p{L}][\p{L}'’\-.]*$/u.test(token));
}

function looksLikeOrganizationOrPublicationName(name: string, _domain: string): boolean {
  const clean = normalizeNameKey(name);
  if (!clean || clean.length < 2) return true;
  const orgMarkers = [
    "editorial board",
    "staff writer",
    "staff writers",
    "newsroom",
    "editorial team",
    "the editors",
    "magazine",
    "review of books",
    "associated press",
    "reuters",
    "bbc news",
  ];
  if (orgMarkers.some((marker) => clean.includes(marker))) return true;
  if (/^the\s+/.test(clean)) return true;
  const organizationTokens = new Set([
    "agency",
    "assets",
    "capital",
    "center",
    "centre",
    "collective",
    "company",
    "corp",
    "corporation",
    "cloud",
    "crypto",
    "daily",
    "digital",
    "editor",
    "editors",
    "funded",
    "games",
    "institute",
    "journal",
    "letter",
    "lab",
    "labs",
    "media",
    "model",
    "network",
    "news",
    "podcast",
    "podcasts",
    "press",
    "repair",
    "review",
    "reviews",
    "research",
    "service",
    "services",
    "staff",
    "stories",
    "studio",
    "team",
    "tech",
    "times",
    "trader",
    "trading",
    "ventures",
    "weekly",
    "world",
  ]);
  if (clean.split(/\s+/).some((token) => organizationTokens.has(token))) return true;
  if (/\band\b|^&|\s&\s/.test(clean)) return true;
  return !looksLikeNaturalPersonName(name) && !looksLikePersonalPseudonym(name, _domain);
}


function looksLikePersonalPseudonym(name: string, domain: string): boolean {
  const clean = name.trim();
  if (!/^\p{L}[\p{L}\p{N}'’_-]{2,31}$/u.test(clean) || /\s/.test(clean)) return false;
  const lower = clean.toLowerCase();
  const blocked = new Set(["staff", "news", "press", "media", "magazine", "journal", "review", "editorial", "team", "newsroom"]);
  if (blocked.has(lower)) return false;
  const domainCore = normalizeHost(domain).split(".")[0] || "";
  const compactDomain = domainCore.replace(/[^a-z0-9]/gi, "").toLowerCase();
  const compactName = lower.replace(/[^\p{L}\p{N}]+/gu, "");
  return compactName.length >= 3 && compactDomain.length >= 3 && (compactDomain === compactName || compactDomain.includes(compactName) || compactName.includes(compactDomain));
}

function hasInstitutionalPublicationDomainEcho(candidate: ColdStartCandidate): boolean {
  if (candidate.primary_category !== "traditional_media") return false;
  const fold = (value: string) => value
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "");
  const host = normalizeHost(candidate.primary_domain);
  const hasExactPersonalFeedEvidence = (candidate.evidence || []).some((item) =>
    item.kind === "author_feed" && normalizeHost(item.url || "") === host
  );
  if (hasExactPersonalFeedEvidence) return false;
  const nameKey = fold(candidate.author_name);
  const hostLabel = fold(host.split(".")[0] || "");
  return Boolean(nameKey && hostLabel && nameKey === hostLabel);
}

function hasPublicationStyledEvidenceName(candidate: ColdStartCandidate): boolean {
  const nameKey = normalizeNameKey(candidate.author_name);
  if (!nameKey) return false;
  return (candidate.evidence || []).some((item) => {
    const sourceName = normalizeNameKey(item.source_name || "");
    if (!sourceName.includes(nameKey)) return false;
    return /\b(?:newsletter|magazine|publication|staff|editors?|newsroom|team)\b/.test(sourceName);
  });
}

function hasVerifiedPersonalPseudonymEvidence(candidate: ColdStartCandidate): boolean {
  if (!looksLikePersonalPseudonym(candidate.author_name, candidate.primary_domain)) return false;
  const nameKey = normalizeNameKey(candidate.author_name);
  const hasSelfFeed = (candidate.evidence || []).some((item) =>
    item.kind === "author_feed" && normalizeNameKey(item.title || "") === nameKey
  );
  if (!hasSelfFeed) return false;
  // A single-token pseudonym that exactly echoes its own publication domain is the
  // publication's brand alias, not yet a verified natural person: the feed title only
  // proves the brand publishes, never who writes it. It only counts as personal-pseudonym
  // evidence when independent evidence corroborates a natural person behind the alias —
  // for example a curated directory or cross-platform profile describing the writer with
  // a person-shaped multi-token name. Without it, admission must fail closed rather than
  // occupy a natural-person seat with a brand placeholder.
  if (!looksLikeNaturalPersonName(candidate.author_name)) {
    // Two forms of external corroboration count:
    // 1. a curated person-directory channel (blogroll, hacker blogs, longreads editors)
    //    whose curation itself attests individual authorship — this is how legitimate
    //    pseudonymous bloggers like dynomight or gwern are verified;
    // 2. evidence text carrying a person-shaped multi-token name tied to the publication.
    const curatedChannels = new Set([
      "blogroll_curated_directory",
      "hacker_blog_posts",
      "kagi_small_web",
      "longreads",
      "al_daily",
    ]);
    const evidence = candidate.evidence || [];
    const curatedAttestation = evidence.some((item) =>
      curatedChannels.has(item.kind || "") || curatedChannels.has((item as { source_name?: string }).source_name || "") ||
      curatedChannels.has((candidate as { discovery_channel?: string }).discovery_channel || "")
    );
    const personNameCorroboration = evidence.some((item) => {
      if (item.kind === "author_feed") return false;
      const text = `${item.title || ""} ${(item as { source_name?: string }).source_name || ""}`;
      return Boolean(text.match(/\b\p{Lu}[\p{Ll}'’-]+(?:\s+\p{Lu}[\p{Ll}'’-]+){1,3}\b/u));
    });
    if (!curatedAttestation && !personNameCorroboration) return false;
  }
  return true;
}

function looksLikePersonStyledTitle(name: string): boolean {
  if (!looksLikeNaturalPersonName(name)) return false;
  const tokens = name.trim().split(/\s+/);
  if (tokens.length < 2 || tokens.length > 4) return false;
  const stopwords = new Set(["a", "an", "and", "as", "at", "by", "for", "from", "in", "of", "on", "the", "to", "with"]);
  return tokens.every((token) => {
    const lower = token.toLowerCase();
    if (stopwords.has(lower)) return false;
    return /^\p{Lu}/u.test(token);
  });
}


function personNameMatchesDomain(authorName: string, domain: string): boolean {
  const fold = (value: string) => value
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .replace(/ø/g, "o")
    .replace(/æ/g, "ae")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "");
  const nameKey = fold(authorName);
  const domainKey = fold(domain);
  if (!nameKey || !domainKey) return false;
  return domainKey.includes(nameKey) || nameKey.includes(domainKey.split(".")[0] || domainKey);
}

function splitMultiAuthorByline(rawName: string): string[] {
  const clean = rawName.trim().replace(/\s+/g, " ");
  if (!clean) return [];
  const parts = clean
    .split(/\s*,\s*|\s+&\s+|\s+and\s+/i)
    .map((part) => part.trim())
    .filter(Boolean);
  if (parts.length > 1 && parts.every((part) => looksLikeNaturalPersonName(part))) return parts;
  return [clean];
}

function isPublicationEchoName(authorName: string, evidence: ReadonlyArray<ColdStartEvidence>): boolean {
  const publicationTitle = evidence.find((item) => item.kind === "substack_leaderboard")?.title || "";
  return Boolean(publicationTitle) && normalizeNameKey(publicationTitle) === normalizeNameKey(authorName);
}

function substackNaturalPersonName(person: SubstackPerson | null, publication: SubstackPublication): string {
  const personName = String(person?.name || "").trim();
  if (looksLikeNaturalPersonName(personName)) return personName;
  const copyrightName = String(publication?.copyright || "").trim();
  const publicationName = String(publication?.name || "").trim();
  if (
    looksLikeNaturalPersonName(copyrightName) &&
    normalizeNameKey(copyrightName) !== normalizeNameKey(publicationName)
  ) {
    return copyrightName;
  }
  return personName;
}

function platformCategoryForDomain(domain: string): ColdStartCategory | null {
  const host = normalizeHost(domain);
  if (!host) return null;
  if (host === "medium.com" || host.endsWith(".medium.com")) return "medium";
  if (host === "substack.com" || host.endsWith(".substack.com")) return "substack";
  if (host === "x.com" || host === "twitter.com") return "x_articles";
  return null;
}

function platformCategoryForCandidate(candidate: ColdStartCandidate): ColdStartCategory | null {
  const direct = platformCategoryForDomain(candidate.primary_domain);
  if (direct) return direct;
  const channel = (candidate.discovery_channel || "").toLowerCase();
  if (channel.includes("substack")) return "substack";
  if (channel.includes("medium")) return "medium";
  if (channel.includes("xworkmind") || channel.includes("x_article")) return "x_articles";
  for (const rawUrl of [candidate.profile_url, candidate.feed_url, candidate.homepage_url]) {
    const platform = rawUrl ? platformCategoryForDomain(rawUrl) : null;
    if (platform) return platform;
  }
  return null;
}

export function reclassifyColdStartCandidateCategories(
  candidates: ColdStartCandidate[],
  catalogCandidates: CatalogCandidate[] = [],
  sourceCategoryByDomain: Record<string, string> = {}
): ColdStartCandidate[] {
  const catalogCategoryByHost = new Map<string, Map<string, number>>();
  for (const catalogCandidate of catalogCandidates) {
    for (const item of catalogCandidate.evidence || []) {
      const category = String(item.source_category || "").trim();
      if (!["traditional_media", "substack", "medium", "independent_blog", "x_articles"].includes(category)) continue;
      let host = normalizeHost(catalogCandidate.primary_domain);
      try {
        if (item.canonical_url) host = normalizeHost(new URL(item.canonical_url).hostname) || host;
      } catch {
        // Keep the candidate host when the article URL is malformed.
      }
      if (!host) continue;
      const counts = catalogCategoryByHost.get(host) || new Map<string, number>();
      counts.set(category, (counts.get(category) || 0) + 1);
      catalogCategoryByHost.set(host, counts);
    }
  }
  return candidates.map((candidate) => {
    const platform = platformCategoryForCandidate(candidate);
    if (platform) return { ...candidate, primary_category: platform };
    const host = normalizeHost(candidate.primary_domain);
    const directoryCategory = sourceCategoryByDomain[host];
    if (
      directoryCategory &&
      ["traditional_media", "substack", "medium", "independent_blog", "x_articles"].includes(directoryCategory) &&
      directoryCategory !== candidate.primary_category
    ) {
      return { ...candidate, primary_category: directoryCategory as ColdStartCategory };
    }
    const counts = catalogCategoryByHost.get(host);
    if (!counts) return candidate;
    const category = [...counts.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))[0]?.[0];
    // Catalog provenance can upgrade weakly-classified curated/blog recall (for example a
    // Longreads recommendation that is actually a WIRED staff article), but it must not
    // downgrade an already explicit editorial classification. Author-bibliography provenance
    // is evidence of ingestion, not proof that a traditional publisher is an independent blog.
    const canUpgradeFromWeakRecall = candidate.primary_category === "independent_blog" || candidate.primary_category === "uncategorized";
    return category && category !== candidate.primary_category && canUpgradeFromWeakRecall
      ? { ...candidate, primary_category: category as ColdStartCategory }
      : candidate;
  });
}

function catalogPrimaryCategory(candidate: CatalogCandidate): ColdStartCategory | "uncategorized" {
  const platform = platformCategoryForDomain(candidate.primary_domain);
  if (platform) return platform;
  const categoryOrder = ["x_articles", "substack", "medium", "traditional_media", "independent_blog"] as const;
  for (const category of categoryOrder) {
    if ((candidate.evidence || []).some((item) => item.source_category === category)) return category;
  }
  for (const category of categoryOrder) {
    if ((candidate.categories || []).includes(category)) return category;
  }
  return "uncategorized";
}


function xHandleFromArticleUrl(rawUrl: string | null | undefined): string | null {
  const clean = (rawUrl || "").trim();
  if (!clean) return null;
  try {
    const url = new URL(clean);
    const host = url.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "x.com" && host !== "twitter.com") return null;
    const segments = url.pathname.split("/").filter(Boolean);
    const first = segments[0] || "";
    if (!/^[A-Za-z0-9_]{1,30}$/.test(first)) return null;
    if (["i", "home", "explore", "search", "settings"].includes(first.toLowerCase())) return null;
    if (!["article", "status"].includes((segments[1] || "").toLowerCase())) return null;
    return first;
  } catch {
    return null;
  }
}

function cleanCatalogPersonNameSegment(segment: string): string {
  let clean = segment.replace(/\s+/g, " ").trim();
  clean = clean.replace(/^written\s+by\s+/i, "").trim();
  clean = clean.replace(/^read\s+by\s+/i, "").trim();
  clean = clean.replace(/^for\s+[A-Z][\p{L}\p{N}.&'’ -]+$/u, "").trim();
  clean = clean.replace(/\s+for\s+[A-Z][\p{L}\p{N}.&'’ -]+$/u, "").trim();
  clean = clean.replace(/\((?:[A-Z]\.)+\)\s*/g, "").trim();
  clean = clean.replace(/[.;\s]+$/g, "").trim();
  return clean;
}

function looksLikeCatalogRoleOrInstitution(segment: string): boolean {
  const clean = normalizeNameKey(segment);
  return /\b(?:phd|dr|professor|researcher|research|associate|assistant|fellow|director|editor|manager|university|institute|center|centre|department|school|consumer|reports|illustrations?|produced|producer|production|read)\b/.test(clean);
}

export function splitCatalogBylineAuthorNames(authorName: string): string[] {
  let clean = (authorName || "").replace(/\s+/g, " ").trim();
  if (!clean) return [];
  const writtenByMatch = clean.match(/^written\s+by\s+(.+?)(?:\s+and\s+read\s+by\s+|(?<=[a-z])and\s+read\s+by\s+).+$/i);
  if (writtenByMatch) clean = writtenByMatch[1] || "";
  const writtenAndReadMatch = clean.match(/^written\s+and\s+read\s+by\s+(.+?)(?:\.\s*produced\b|\s+produced\b|$)/i);
  if (writtenAndReadMatch) clean = writtenAndReadMatch[1] || "";
  const roughSegments = clean
    .replace(/\s*,\s*and\s+/g, ", ")
    .split(/[;,]/)
    .flatMap((part) => looksLikeCatalogRoleOrInstitution(part) ? [part] : part.split(/\s+\band\s+/i));
  const people: string[] = [];
  const seen = new Set<string>();
  for (const rough of roughSegments) {
    const person = cleanCatalogPersonNameSegment(rough);
    if (!person || !looksLikeNaturalPersonName(person)) continue;
    if (person.toLowerCase().startsWith("the ")) continue;
    if (looksLikeCatalogRoleOrInstitution(person)) continue;
    const key = normalizeNameKey(person);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    people.push(person);
  }
  return people;
}

export function catalogCandidateToColdStart(candidate: CatalogCandidate, inputPriority: number): ColdStartCandidate {
  const evidence = (candidate.evidence || []).map((item) => ({
    kind: "catalog_article" as const,
    url: item.canonical_url,
    canonical_url: item.canonical_url,
    title: item.title || null,
    source_name: item.source_name || null,
    source_category: item.source_category || null,
    content_kind: item.content_kind || null,
    observed_at: item.published_at || item.discovered_at || null,
    source_feed_url: item.source_feed_url || null,
  }));
  const sourceFeedUrl = (candidate.evidence || [])
    .map((item) => (item.source_feed_url || "").trim())
    .find((url) => /^https?:\/\//i.test(url)) || null;
  const primaryCategory = catalogPrimaryCategory(candidate);
  const xHandle = primaryCategory === "x_articles"
    ? (candidate.evidence || []).map((item) => xHandleFromArticleUrl(item.canonical_url)).find((handle) => Boolean(handle)) || null
    : null;
  const rawCandidateAuthorName = splitCatalogBylineAuthorNames(candidate.author_name)[0] || candidate.author_name;
  const cleanedCandidateAuthorName =
    sanitizeAuthorDisplayName(
      rawCandidateAuthorName,
      candidate.primary_domain,
      candidate.evidence?.[0]?.source_name
    ) || rawCandidateAuthorName;
  return {
    seed_key: candidate.seed_key,
    author_name: cleanedCandidateAuthorName,
    primary_domain: candidate.primary_domain,
    primary_category: primaryCategory,
    discovery_channel: "existing_catalog_byline",
    article_url: candidate.evidence?.[0]?.canonical_url || null,
    profile_url: xHandle ? `https://x.com/${encodeURIComponent(xHandle)}` : null,
    feed_url: sourceFeedUrl,
    handle: xHandle,
    observed_at: candidate.latest_published_at || null,
    evidence,
    input_priority: inputPriority,
  };
}

export function catalogCandidateToColdStartVariants(candidate: CatalogCandidate, inputPriority: number): ColdStartCandidate[] {
  const names = splitCatalogBylineAuthorNames(candidate.author_name);
  const base = catalogCandidateToColdStart(candidate, inputPriority);
  if (names.length <= 1) return [base];
  return names.map((name, index) => ({
    ...base,
    seed_key: `${candidate.seed_key}::writer:${normalizeNameKey(name)}`,
    author_name: name,
    input_priority: inputPriority + index * 0.01,
  }));
}

export function sourceDirectoryEntryToColdStartCandidate(
  entry: DiscoverCatalogSourceDirectoryEntry,
  inputPriority: number
): ColdStartCandidate | null {
  const domain = normalizeHost(entry.domain || "");
  const authorName = sanitizeAuthorDisplayName(entry.default_author, domain, entry.name);
  const feedUrl = (entry.feed_url || "").trim();
  if (!authorName || !domain || !/^https?:\/\//i.test(feedUrl)) return null;
  if (entry.is_active === false || entry.is_withdrawn === true) return null;
  if (entry.kind !== "author" && entry.kind !== "newsletter") return null;
  if (looksLikeOrganizationOrPublicationName(authorName, domain)) return null;
  const rawCategory = (entry.source_category || "").trim();
  const primaryCategory = (CATEGORY_ORDER as readonly string[]).includes(rawCategory)
    ? rawCategory as ColdStartCategory
    : "uncategorized";
  const homepageUrl = `https://${domain}/`;
  return {
    seed_key: `source-directory:${domain}:${normalizeNameKey(authorName)}`,
    author_name: authorName,
    primary_domain: domain,
    primary_category: primaryCategory,
    discovery_channel: "curated_source_directory",
    article_url: null,
    profile_url: homepageUrl,
    homepage_url: homepageUrl,
    feed_url: feedUrl,
    handle: null,
    evidence: [{
      kind: "author_feed",
      url: feedUrl,
      title: entry.name || null,
      source_name: entry.name || null,
      source_category: rawCategory || null,
    }],
    input_priority: inputPriority,
  };
}

function substackPersonEvidence(item: SubstackLeaderboardItem): { person: SubstackPerson | null; rejection: string | null } {
  const publication = item?.publication && typeof item.publication === "object" ? item.publication : null;
  const user = item?.user && typeof item.user === "object" ? item.user : null;
  if (!publication) return { person: null, rejection: "missing_publication" };
  const contributors = Array.isArray(publication.contributors) ? publication.contributors : [];
  const owner = contributors.find((entry) => entry && entry.owner === true) || null;
  const primaryUserId = publication.primary_user_id ?? publication.author_id ?? publication.user_id ?? null;
  if (user?.id && primaryUserId && String(user.id) === String(primaryUserId)) {
    return { person: user, rejection: null };
  }
  if (owner?.user_id && primaryUserId && String(owner.user_id) === String(primaryUserId)) {
    return { person: owner, rejection: null };
  }
  if (owner?.user_id && !primaryUserId) return { person: owner, rejection: null };
  if (user?.id && !primaryUserId) return { person: user, rejection: null };
  return { person: null, rejection: "publication_without_verified_person_owner" };
}

function substackBaseUrl(publication: SubstackPublication): string {
  const raw = typeof publication?.base_url === "string" ? publication.base_url.trim() : "";
  if (/^https:\/\//i.test(raw)) return raw.replace(/\/+$/, "");
  const hostname = typeof publication?.hostname === "string" ? publication.hostname.trim() : "";
  if (hostname) return `https://${hostname.replace(/\/+$/, "")}`;
  const subdomain = typeof publication?.subdomain === "string" ? publication.subdomain.trim() : "";
  return subdomain ? `https://${subdomain}.substack.com` : "";
}

async function fetchSubstackJson(
  url: string,
  fetchImpl: FetchLike,
  requestCounts: Record<string, number>,
  throttleState?: { nextAt: number; minIntervalMs: number; baseIntervalMs?: number }
): Promise<unknown> {
  let lastError: Error | null = null;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    if (throttleState && throttleState.minIntervalMs > 0) {
      const waitMs = Math.max(0, throttleState.nextAt - Date.now());
      if (waitMs > 0) await authorDelay(waitMs);
      throttleState.nextAt = Date.now() + throttleState.minIntervalMs;
    }
    requestCounts.substack_api = (requestCounts.substack_api || 0) + 1;
    const resp = await fetchImpl(url, {
      headers: {
        Accept: "application/json",
        "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
      },
      signal: AbortSignal.timeout(15000),
    } as RequestInit);
    if (resp.ok) {
      if (throttleState?.baseIntervalMs) {
        throttleState.minIntervalMs = Math.max(
          throttleState.baseIntervalMs,
          Math.floor(throttleState.minIntervalMs * 0.8)
        );
      }
      return resp.json();
    }
    lastError = new Error(`substack_http_${resp.status}`);
    if ((resp.status !== 429 && resp.status < 500) || attempt === 1) break;
    if (throttleState) {
      const retryAfterSeconds = Number.parseFloat(resp.headers.get("retry-after") || "");
      const retryAfterMs = Number.isFinite(retryAfterSeconds) ? retryAfterSeconds * 1000 : 0;
      const minimumRetryMs = throttleState.baseIntervalMs
        ? Math.max(10, throttleState.baseIntervalMs * 2)
        : 1000;
      throttleState.minIntervalMs = Math.min(5000, Math.max(throttleState.minIntervalMs * 2, retryAfterMs, minimumRetryMs));
      throttleState.nextAt = Date.now() + throttleState.minIntervalMs;
    }
  }
  throw lastError || new Error("substack_fetch_failed");
}

export async function fetchSubstackLeaderboardCandidates(options: {
  maxCategories?: number;
  maxPagesPerCategory?: number;
  minIntervalMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const maxCategories = Math.max(1, Math.min(37, options.maxCategories ?? 37));
  const maxPages = Math.max(1, Math.min(4, options.maxPagesPerCategory ?? 1));
  const errors: string[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const byIdentity = new Map<string, ColdStartCandidate>();
  const baseSubstackIntervalMs = Math.max(0, options.minIntervalMs ?? 150);
  const throttleState = { nextAt: 0, minIntervalMs: baseSubstackIntervalMs, baseIntervalMs: baseSubstackIntervalMs };

  let categories: SubstackCategory[] = [];
  try {
    const rawCategories = await fetchSubstackJson(
      "https://substack.com/api/v1/categories?purpose=leaderboard",
      fetchImpl,
      requestCounts,
      throttleState
    );
    categories = (Array.isArray(rawCategories) ? rawCategories as SubstackCategory[] : [])
      .filter((category) => category && category.deprecated !== true && category.leaderboard_enabled !== false)
      .sort((a, b) => {
        const rankA = typeof a.rank === "number" ? a.rank : 999;
        const rankB = typeof b.rank === "number" ? b.rank : 999;
        if (rankA !== rankB) return rankA - rankB;
        return String(a.slug || a.id).localeCompare(String(b.slug || b.id));
      })
      .slice(0, maxCategories);
  } catch (err) {
    errors.push(`categories:${err instanceof Error ? err.message : "fetch_failed"}`);
  }

  let inputPriority = 10_000;
  for (const category of categories) {
    for (const kind of ["paid", "trending"] as const) {
      for (let page = 1; page <= maxPages; page += 1) {
        const endpoint = `https://substack.com/api/v1/category/leaderboard/${encodeURIComponent(String(category.id))}/${kind}?page=${page}`;
        let payload: SubstackLeaderboardPayload;
        try {
          payload = (await fetchSubstackJson(endpoint, fetchImpl, requestCounts, throttleState)) as SubstackLeaderboardPayload;
        } catch (err) {
          errors.push(`${category.slug || category.id}/${kind}/p${page}:${err instanceof Error ? err.message : "fetch_failed"}`);
          continue;
        }
        const items = Array.isArray(payload?.items) ? payload.items : [];
        for (const [index, item] of items.entries()) {
          const publication = item?.publication || {};
          const { person, rejection } = substackPersonEvidence(item);
          const authorName = substackNaturalPersonName(person, publication);
          const baseUrl = substackBaseUrl(publication);
          const domain = normalizeHost(baseUrl);
          const rank = index + 1 + (page - 1) * 25;
          const seedKey = `substack:${domain}:${String(person?.id || authorName).toLowerCase()}`;
          if (!person || !authorName || !domain) {
            rejected.push({
              seed_key: seedKey,
              author_name: authorName || String(publication.name || ""),
              primary_domain: domain,
              reason: rejection || "missing_verified_person_or_source",
              discovery_channel: `substack_leaderboard_${kind}`,
            });
            continue;
          }
          const handle = String(person.handle || "").trim().replace(/^@+/, "") || null;
          const candidate: ColdStartCandidate = {
            seed_key: seedKey,
            author_name: authorName,
            handle,
            primary_domain: domain,
            primary_category: "substack",
            discovery_channel: `substack_leaderboard_${kind}`,
            profile_url: handle ? `https://substack.com/@${encodeURIComponent(handle)}` : null,
            homepage_url: baseUrl || null,
            feed_url: baseUrl ? `${baseUrl}/feed` : null,
            original_rank: rank,
            topic: String(category.name || category.slug || "") || null,
            observed_at: observedAt,
            evidence: [
              {
                kind: "substack_leaderboard",
                url: `https://substack.com/leaderboard/${encodeURIComponent(String(category.slug || category.id))}`,
                title: String(publication.name || authorName),
                source_name: "Substack official leaderboard",
                original_rank: rank,
                topic: String(category.name || category.slug || "") || null,
                observed_at: observedAt,
              },
              ...(baseUrl
                ? [{ kind: "author_feed" as const, url: `${baseUrl}/feed`, title: String(publication.name || authorName) }]
                : []),
            ],
            input_priority: inputPriority,
          };
          inputPriority += 1;
          const personId = String(person.id || person.user_id || normalizeNameKey(authorName));
          const dedupeKey = `substack-user:${personId}`;
          const existing = byIdentity.get(dedupeKey);
          if (!existing) {
            byIdentity.set(dedupeKey, candidate);
          } else {
            for (const item of candidate.evidence) {
              if (!existing.evidence.some((current) => current.kind === item.kind && current.url === item.url)) {
                existing.evidence.push(item);
              }
            }
            existing.input_priority = Math.min(existing.input_priority, candidate.input_priority);
            const authorNameScore = (name: string, evidence: ReadonlyArray<ColdStartEvidence>): number => {
              if (!looksLikeNaturalPersonName(name)) return 0;
              return isPublicationEchoName(name, evidence) ? 1 : 2;
            };
            if (authorNameScore(candidate.author_name, candidate.evidence) > authorNameScore(existing.author_name, existing.evidence)) {
              existing.author_name = candidate.author_name;
            }
            if ((candidate.original_rank || 9999) < (existing.original_rank || 9999)) {
              existing.original_rank = candidate.original_rank;
              existing.topic = candidate.topic;
              existing.primary_domain = candidate.primary_domain;
              existing.homepage_url = candidate.homepage_url;
              existing.feed_url = candidate.feed_url;
              existing.article_url = candidate.article_url;
            }
          }
        }
        if (!payload?.more) break;
      }
    }
  }

  return { candidates: Array.from(byIdentity.values()), rejected, errors };
}

function backendConfigured(env: AuthorRegistryEnv): boolean {
  return Boolean(env.DJANGO_BACKEND || (env.BACKEND_ORIGIN || "").trim());
}

async function fetchDjangoJson(env: AuthorRegistryEnv, path: string): Promise<unknown> {
  const workerSecret = (env.WORKER_SHARED_SECRET || env.INTERNAL_WORKER_SECRET || "").trim();
  if (!workerSecret) throw new Error("missing_worker_secret");
  const headers = {
    Accept: "application/json",
    "X-Worker-Secret": workerSecret,
  };
  const backendOrigin = (env.BACKEND_ORIGIN || "").trim().replace(/\/+$/, "");
  if (backendOrigin) {
    const resp = await fetch(`${backendOrigin}${path}`, { headers });
    if (!resp.ok) throw new Error(`django_http_${resp.status}`);
    return resp.json();
  }
  if (!env.DJANGO_BACKEND) throw new Error("missing_django_backend");
  const backendBinding = env.DJANGO_BACKEND;
  const { primaryInstance, fallbackInstance } = selectWorkflowDjangoContainerPool(env);
  const resp = await fetchDjangoWithCapacityFallback({
    primaryInstance,
    fallbackInstance,
    makeRequest: () => new Request(`https://django.readerpod.internal${path}`, { headers }),
    getStub: (name) => getDjangoContainerStub(backendBinding, name),
    allowNonCapacityGetFallback: true,
    isTimeoutError: isUpstreamTimeoutError,
  });
  if (!resp.ok) throw new Error(`django_http_${resp.status}`);
  return resp.json();
}

export async function fetchCatalogColdStartCandidates(
  env: AuthorRegistryEnv,
  limit = 2000,
  requestCounts: Record<string, number> = {}
): Promise<CatalogCandidatesResponse> {
  requestCounts.django_catalog_candidates = (requestCounts.django_catalog_candidates || 0) + 1;
  return (await fetchDjangoJson(
    env,
    `/v1/authors/cold-start/catalog-candidates?limit=${encodeURIComponent(String(limit))}`
  )) as CatalogCandidatesResponse;
}

function rejectCandidate(candidate: ColdStartCandidate, reason: string): ColdStartCandidateRejection {
  return {
    seed_key: candidate.seed_key,
    author_name: candidate.author_name,
    primary_domain: candidate.primary_domain,
    reason,
    discovery_channel: candidate.discovery_channel,
  };
}


function compactNameEvidenceToken(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]/g, "");
}

function xHandleAlignsWithDisplayName(name: string, handle: string): boolean {
  const tokens = name.trim().toLowerCase().match(/[a-z]+/g) || [];
  if (tokens.length < 2) return false;
  const first = tokens[0] || "";
  const last = tokens[tokens.length - 1] || "";
  if (!first || !last) return false;
  const rest = tokens.slice(1).join("");
  const full = tokens.join("");
  const firstLast = `${first}${last}`;
  const firstInitial = first[0] || "";
  const compactHandle = compactNameEvidenceToken(handle.replace(/^@+/, ""));
  if (!compactHandle) return false;
  const alignedForms = [full, firstLast, `${rest}${firstInitial}`, `${firstInitial}${rest}`, rest];
  return alignedForms.some((form) =>
    form.length >= 4 && (compactHandle.includes(form) || (compactHandle.length >= 4 && form.includes(compactHandle)))
  );
}

function hasPlausibleXNaturalPersonIdentity(candidate: ColdStartCandidate): boolean {
  const clean = normalizeNameKey(candidate.author_name);
  const tokens = clean.split(/\s+/).filter(Boolean);
  if (!looksLikeNaturalPersonName(candidate.author_name)) return false;
  if (!clean.startsWith("the ") && tokens.length >= 2 && ((tokens[tokens.length - 1] || "").length >= 2 || tokens.length >= 3)) {
    const handle = (candidate.handle || "").trim();
    const compactHandle = compactNameEvidenceToken(handle);
    const fullName = compactNameEvidenceToken(candidate.author_name);
    const exactDisplayHandle = Boolean(fullName && compactHandle === fullName);
    // A media/channel suffix is not evidence of an individual writer unless the complete
    // display name itself is the handle. Partial surname matches on YouTube/channel-style
    // handles are too weak for first-wave natural-person admission.
    if (!exactDisplayHandle && /(?:youtube|channel|show|podcast)/i.test(compactHandle)) return false;
    return Boolean(handle) && xHandleAlignsWithDisplayName(candidate.author_name, handle);
  }
  return false;
}

function hasVerifiedXArticleSeedEvidence(candidate: ColdStartCandidate): boolean {
  if (candidate.primary_category !== "x_articles") return false;
  const handle = (candidate.handle || candidate.author_name.replace(/^@+/, "")).trim();
  if (!handle) return false;
  return (candidate.evidence || []).some((evidence) => {
    if (evidence.content_kind !== "x_article") return false;
    const host = coldStartEvidenceHost(evidence.canonical_url || evidence.url);
    return host === "x.com" || host === "twitter.com";
  });
}

function normalizeColdStartIdentityUrl(url: string | null | undefined): string {
  if (!url) return "";
  try {
    const parsed = new URL(url);
    parsed.hash = "";
    parsed.search = "";
    return `${parsed.hostname.toLowerCase().replace(/^www\./, "")}${parsed.pathname.replace(/\/+$/, "")}`.toLowerCase();
  } catch {
    return "";
  }
}

function hasStrongColdStartIdentityOverlap(a: ColdStartCandidate, b: ColdStartCandidate): boolean {
  const handleA = (a.handle || "").trim().replace(/^@+/, "").toLowerCase();
  const handleB = (b.handle || "").trim().replace(/^@+/, "").toLowerCase();
  if (handleA && handleB && handleA === handleB) return true;
  for (const field of ["profile_url", "homepage_url", "feed_url"] as const) {
    const left = normalizeColdStartIdentityUrl(a[field]);
    const right = normalizeColdStartIdentityUrl(b[field]);
    if (left && right && left === right) return true;
  }
  return false;
}

function mergeStronglyLinkedColdStartCandidate(target: ColdStartCandidate, source: ColdStartCandidate): void {
  const evidenceKeys = new Set((target.evidence || []).map((item) => `${item.kind}:${item.canonical_url || item.url || ""}`));
  for (const item of source.evidence || []) {
    const key = `${item.kind}:${item.canonical_url || item.url || ""}`;
    if (evidenceKeys.has(key)) continue;
    evidenceKeys.add(key);
    target.evidence.push(item);
  }
  for (const field of ["article_url", "profile_url", "homepage_url", "feed_url", "handle", "topic"] as const) {
    if (!target[field] && source[field]) target[field] = source[field];
  }
  if (!target.observed_at || (source.observed_at && source.observed_at > target.observed_at)) target.observed_at = source.observed_at;
  target.input_priority = Math.min(target.input_priority, source.input_priority);
}

export function coldStartCandidateSeedArticleUrls(candidate: ColdStartCandidate): string[] {
  return Array.from(new Set(
    (candidate.evidence || [])
      .filter((item) => item.kind === "xworkmind_article" && item.content_kind === "x_article")
      .map((item) => String(item.canonical_url || item.url || "").trim())
      .filter((url) => /^https?:\/\//i.test(url))
  )).slice(0, 5);
}

export function selectColdStartCandidates(
  candidates: ColdStartCandidate[],
  quotas: Record<string, number> = { ...AUTHOR_COLD_START_QUOTAS },
  targetTotal = AUTHOR_COLD_START_TARGET
): ColdStartSelectionResult {
  const rejected: ColdStartCandidateRejection[] = [];
  const eligible: ColdStartCandidate[] = [];
  const seenSeeds = new Set<string>();
  const seenNames = new Map<string, ColdStartCandidate[]>();
  for (const candidate of [...candidates].sort((a, b) => a.input_priority - b.input_priority || a.seed_key.localeCompare(b.seed_key))) {
    const seedDedupe = `${normalizeHost(candidate.primary_domain)}::${normalizeNameKey(candidate.author_name)}`;
    if (!candidate.author_name.trim() || !normalizeHost(candidate.primary_domain)) {
      rejected.push(rejectCandidate(candidate, "missing_identity_or_domain"));
      continue;
    }
    if (seenSeeds.has(seedDedupe)) {
      rejected.push(rejectCandidate(candidate, "duplicate_seed_identity"));
      continue;
    }
    seenSeeds.add(seedDedupe);
    if (candidate.primary_category === "uncategorized") {
      rejected.push(rejectCandidate(candidate, "uncategorized_discovery_evidence"));
      continue;
    }
    const hasXArticleEvidence = hasVerifiedXArticleSeedEvidence(candidate);
    if (hasXArticleEvidence && !hasPlausibleXNaturalPersonIdentity(candidate)) {
      rejected.push(rejectCandidate(candidate, "natural_person_evidence_missing"));
      continue;
    }
    if (
      (looksLikeOrganizationOrPublicationName(candidate.author_name, candidate.primary_domain) ||
        hasInstitutionalPublicationDomainEcho(candidate) ||
        hasPublicationStyledEvidenceName(candidate) ||
        (isPublicationEchoName(candidate.author_name, candidate.evidence) && !looksLikeNaturalPersonName(candidate.author_name))) &&
      !hasVerifiedPersonalPseudonymEvidence(candidate)
    ) {
      rejected.push(rejectCandidate(candidate, "organization_or_publication_not_natural_person"));
      continue;
    }
    if (!candidate.article_url && !candidate.feed_url && !candidate.profile_url && !candidate.homepage_url) {
      rejected.push(rejectCandidate(candidate, "no_homepage_feed_route_or_archive_candidate"));
      continue;
    }
    const exactNameKey = normalizeNameKey(candidate.author_name);
    if (exactNameKey) {
      const priorSameName = seenNames.get(exactNameKey) || [];
      if (priorSameName.length > 0) {
        const stronglyLinkedPrior = priorSameName.find((prior) => hasStrongColdStartIdentityOverlap(prior, candidate));
        if (stronglyLinkedPrior) {
          mergeStronglyLinkedColdStartCandidate(stronglyLinkedPrior, candidate);
          rejected.push(rejectCandidate(candidate, "duplicate_cross_platform_identity"));
          continue;
        }
        // Equal normalized names are weak identity evidence only. Do not let ambiguous cross-domain
        // copies consume two first-wave slots or silently merge possible namesakes; author-controlled
        // migration links/strong sameAs evidence can still unify them during enrichment.
        rejected.push(rejectCandidate(candidate, "unresolved_exact_name_duplicate"));
        continue;
      }
      priorSameName.push(candidate);
      seenNames.set(exactNameKey, priorSameName);
    }
    eligible.push(candidate);
  }

  const selected: ColdStartCandidate[] = [];
  const selectedKeys = new Set<string>();
  const quotaCounts: Record<string, number> = Object.fromEntries(CATEGORY_ORDER.map((category) => [category, 0]));
  const initialQuotaCounts: Record<string, number> = Object.fromEntries(CATEGORY_ORDER.map((category) => [category, 0]));
  const byCategory = new Map<string, ColdStartCandidate[]>();
  for (const candidate of eligible) {
    const list = byCategory.get(candidate.primary_category) || [];
    list.push(candidate);
    byCategory.set(candidate.primary_category, list);
  }
  const eligibleSupplyCounts = Object.fromEntries(
    CATEGORY_ORDER.map((category) => [category, (byCategory.get(category) || []).length])
  );
  for (const category of CATEGORY_ORDER) {
    const target = Math.max(0, quotas[category] ?? 0);
    for (const candidate of (byCategory.get(category) || []).slice(0, target)) {
      if (selected.length >= targetTotal) break;
      selected.push(candidate);
      selectedKeys.add(candidate.seed_key);
      quotaCounts[category] += 1;
      initialQuotaCounts[category] += 1;
    }
  }

  let redistributed = 0;
  if (selected.length < targetTotal) {
    for (const candidate of eligible) {
      if (selected.length >= targetTotal) break;
      if (selectedKeys.has(candidate.seed_key)) continue;
      selected.push(candidate);
      selectedKeys.add(candidate.seed_key);
      quotaCounts[candidate.primary_category] = (quotaCounts[candidate.primary_category] || 0) + 1;
      redistributed += 1;
    }
  }

  return {
    selected,
    remaining: eligible.filter((candidate) => !selectedKeys.has(candidate.seed_key)),
    rejected,
    quota_counts: quotaCounts,
    initial_quota_counts: initialQuotaCounts,
    eligible_supply_counts: eligibleSupplyCounts,
    quota_targets: Object.fromEntries(CATEGORY_ORDER.map((category) => [category, quotas[category] ?? 0])),
    redistributed_count: redistributed,
  };
}

function coldStartEvidenceHost(url: string | null | undefined): string {
  if (!url || !/^https?:\/\//i.test(url)) return "";
  try {
    return new URL(url).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return "";
  }
}

function isCrossPlatformColdStartCandidate(candidate: ColdStartCandidate): boolean {
  const hosts = new Set<string>();
  for (const evidence of candidate.evidence || []) {
    const evidenceHost = coldStartEvidenceHost(evidence.canonical_url || evidence.url);
    if (evidenceHost) hosts.add(evidenceHost);
  }
  for (const url of [candidate.article_url, candidate.profile_url, candidate.homepage_url, candidate.feed_url]) {
    const host = coldStartEvidenceHost(url);
    if (host) hosts.add(host);
  }
  return hosts.size > 1;
}



export const TRADITIONAL_MEDIA_CONTRIBUTOR_SITEMAPS = [
  {
    sourceName: "The New Yorker",
    sitemapUrl: "https://www.newyorker.com/contributors-sitemap.xml",
    parser: "conde_og_title",
  },
  {
    sourceName: "Wired",
    sitemapUrl: "https://www.wired.com/contributors-sitemap.xml",
    parser: "conde_og_title",
  },
  {
    sourceName: "Vanity Fair",
    sitemapUrl: "https://www.vanityfair.com/contributors-sitemap.xml",
    parser: "conde_og_title",
  },
  {
    sourceName: "GQ",
    sitemapUrl: "https://www.gq.com/contributors-sitemap.xml",
    parser: "conde_og_title",
  },
  {
    sourceName: "Noema",
    sitemapUrl: "https://www.noemamag.com/author-sitemap.xml",
    parser: "wordpress_author_at",
  },
  {
    sourceName: "The Athletic",
    sitemapUrl: "https://www.nytimes.com/athletic/sitemap-authors.xml",
    parser: "athletic_title",
  },
] as const;

type TraditionalMediaSitemapSource = (typeof TRADITIONAL_MEDIA_CONTRIBUTOR_SITEMAPS)[number];

function decodeXmlEntities(value: string): string {
  return value
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&apos;/g, "'")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&");
}

function parseSitemapUrlEntries(xml: string): Array<{ url: string; lastmod: string | null }> {
  const entries: Array<{ url: string; lastmod: string | null }> = [];
  for (const match of xml.matchAll(/<url>([\s\S]*?)<\/url>/g)) {
    const block = match[1] || "";
    const loc = /<loc>([\s\S]*?)<\/loc>/.exec(block)?.[1]?.trim();
    if (!loc) continue;
    const lastmod = /<lastmod>([\s\S]*?)<\/lastmod>/.exec(block)?.[1]?.trim() || null;
    entries.push({ url: decodeXmlEntities(loc), lastmod });
  }
  return entries;
}

function extractMetaPropertyContent(html: string, property: string): string {
  const escaped = property.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const patterns = [
    new RegExp(`<meta[^>]+property=["']${escaped}["'][^>]+content=["']([^"']*)["']`, "i"),
    new RegExp(`<meta[^>]+content=["']([^"']*)["'][^>]+property=["']${escaped}["']`, "i"),
  ];
  for (const pattern of patterns) {
    const value = pattern.exec(html)?.[1];
    if (value) return decodeXmlEntities(value).replace(/\s+/g, " ").trim();
  }
  return "";
}

function jsonLdPersonDescription(value: unknown): string {
  if (!value || typeof value !== "object") return "";
  if (Array.isArray(value)) {
    for (const item of value) {
      const nested = jsonLdPersonDescription(item);
      if (nested) return nested;
    }
    return "";
  }
  const record = value as Record<string, unknown>;
  if (record["@type"] === "Person" && typeof record.description === "string" && record.description.trim()) {
    return record.description.replace(/\s+/g, " ").trim();
  }
  for (const nestedValue of Object.values(record)) {
    const nested = jsonLdPersonDescription(nestedValue);
    if (nested) return nested;
  }
  return "";
}

function extractJsonLdPersonDescription(html: string): string {
  for (const match of html.matchAll(/<script[^>]+type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    try {
      const description = jsonLdPersonDescription(JSON.parse((match[1] || "").trim()));
      if (description) return description;
    } catch {
      // Ignore unrelated or malformed JSON-LD blocks on magazine profile pages.
    }
  }
  return "";
}

function extractTraditionalProfileAuthorName(html: string, parser: TraditionalMediaSitemapSource["parser"]): string {
  if (parser === "conde_og_title") {
    const ogTitle = extractMetaPropertyContent(html, "og:title");
    if (ogTitle) return ogTitle;
  }
  const title = decodeXmlEntities(/<title[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1] || "")
    .replace(/\s+/g, " ")
    .trim();
  if (!title) return "";
  if (parser === "wordpress_author_at") {
    return title.split(/,\s*Author at\s/i)[0].trim();
  }
  if (parser === "athletic_title") {
    const ogTitle = extractMetaPropertyContent(html, "og:title");
    return (ogTitle || title).replace(/\s+-\s+The Athletic\s*$/i, "").trim();
  }
  return title
    .replace(/\s+Latest Articles\s*\|.*$/i, "")
    .replace(/\s+-\s+Bio, latest news and articles\s*\|.*$/i, "")
    .replace(/\s*\|.*$/, "")
    .trim();
}

async function fetchTextWithThrottle(
  url: string,
  fetchImpl: FetchLike,
  throttleState: { nextAt: number; minIntervalMs: number },
  accept: string
): Promise<{ status: number; text: string }> {
  if (throttleState.minIntervalMs > 0) {
    const waitMs = Math.max(0, throttleState.nextAt - Date.now());
    if (waitMs > 0) await authorDelay(waitMs);
    throttleState.nextAt = Date.now() + throttleState.minIntervalMs;
  }
  const resp = await fetchImpl(url, {
    headers: {
      Accept: accept,
      "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
    },
    signal: AbortSignal.timeout(12000),
  } as RequestInit);
  return { status: resp.status, text: await resp.text() };
}


function extractPreloadedContributorArticleUrls(html: string, maxItems = 2): string[] {
  const marker = "window.__PRELOADED_STATE__ = ";
  const start = html.indexOf(marker);
  if (start < 0) return [];
  const jsonStart = start + marker.length;
  const end = html.indexOf(";</script>", jsonStart);
  if (end < 0) return [];
  try {
    const parsed = JSON.parse(html.slice(jsonStart, end)) as {
      transformed?: { recentWork?: { items?: Array<{ contentType?: unknown; url?: unknown }> } };
    };
    return (parsed.transformed?.recentWork?.items || [])
      .filter((item) => item && item.contentType === "article" && typeof item.url === "string")
      .slice(0, maxItems)
      .map((item) => item.url as string);
  } catch {
    return [];
  }
}

function jsonLdTypeNames(value: unknown): string[] {
  if (!value || typeof value !== "object") return [];
  const type = (value as Record<string, unknown>)["@type"];
  const items = Array.isArray(type) ? type : [type];
  return items.filter((item): item is string => typeof item === "string").map((item) => item.toLowerCase());
}

function isJsonLdArticleNode(value: unknown): boolean {
  return jsonLdTypeNames(value).some((type) => type.includes("article") || type === "blogposting");
}

function isJsonLdPageNode(value: unknown): boolean {
  return jsonLdTypeNames(value).some((type) => type.endsWith("page") || type === "webpage");
}

function flattenJsonLdNodes(value: unknown, nodes: Array<Record<string, unknown>>): void {
  if (Array.isArray(value)) {
    for (const item of value) flattenJsonLdNodes(item, nodes);
    return;
  }
  if (!value || typeof value !== "object") return;
  const record = value as Record<string, unknown>;
  nodes.push(record);
  if (record["@graph"]) flattenJsonLdNodes(record["@graph"], nodes);
}

function jsonLdNodeId(value: unknown): string {
  if (!value || typeof value !== "object") return "";
  const id = (value as Record<string, unknown>)["@id"];
  return typeof id === "string" ? id.trim() : "";
}

function jsonLdUrlishValues(value: Record<string, unknown>): string[] {
  const values: string[] = [];
  for (const key of ["url", "mainEntityOfPage", "@id"]) {
    const field = value[key];
    const items = Array.isArray(field) ? field : [field];
    for (const item of items) {
      if (typeof item === "string") values.push(item);
      else if (item && typeof item === "object") {
        const nested = item as Record<string, unknown>;
        if (typeof nested["@id"] === "string") values.push(nested["@id"]);
        if (typeof nested.url === "string") values.push(nested.url);
      }
    }
  }
  return values;
}

function comparableArticleUrl(raw: string): string {
  try {
    const url = new URL(raw);
    url.hash = "";
    url.search = "";
    return url.toString().replace(/\/+$/, "").toLowerCase();
  } catch {
    return raw.replace(/\/+$/, "").toLowerCase();
  }
}

function collectJsonLdAuthorFieldNames(field: unknown, names: Set<string>): void {
  if (!field) return;
  const items = Array.isArray(field) ? field : [field];
  for (const item of items) {
    if (typeof item === "string" && item.trim()) names.add(item.trim());
    else if (item && typeof item === "object") {
      const name = (item as Record<string, unknown>).name;
      if (typeof name === "string" && name.trim()) names.add(name.trim());
    }
  }
}

function primaryJsonLdArticleNodes(
  nodes: Array<Record<string, unknown>>,
  articleUrl: string | null
): Array<Record<string, unknown>> {
  const articleNodes = nodes.filter((node) => isJsonLdArticleNode(node));
  if (articleNodes.length === 0) return [];
  const primary: Array<Record<string, unknown>> = [];
  const byId = new Map<string, Record<string, unknown>>();
  for (const node of articleNodes) {
    const id = jsonLdNodeId(node);
    if (id) byId.set(id, node);
  }
  for (const pageNode of nodes.filter((node) => isJsonLdPageNode(node))) {
    const mainEntities = Array.isArray(pageNode.mainEntity) ? pageNode.mainEntity : [pageNode.mainEntity];
    for (const mainEntity of mainEntities) {
      if (!mainEntity || typeof mainEntity !== "object") continue;
      const mainEntityRecord = mainEntity as Record<string, unknown>;
      if (isJsonLdArticleNode(mainEntityRecord)) primary.push(mainEntityRecord);
      const referenced = byId.get(jsonLdNodeId(mainEntityRecord));
      if (referenced) primary.push(referenced);
    }
  }
  const uniquePrimary = Array.from(new Set(primary));
  if (uniquePrimary.length > 0) return uniquePrimary;
  if (articleUrl) {
    const expected = comparableArticleUrl(articleUrl);
    const urlMatched = articleNodes.filter((node) =>
      jsonLdUrlishValues(node).some((value) => comparableArticleUrl(value) === expected)
    );
    if (urlMatched.length > 0) return urlMatched;
  }
  // Multiple article nodes without a primary-page relation are ambiguous: related-card
  // metadata must not become evidence for the article actually being verified.
  return articleNodes.length === 1 ? articleNodes : [];
}

function extractArticleHtmlTitle(html: string): string | null {
  const title = decodeXmlEntities(/<title[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1] || "")
    .replace(/\s+/g, " ")
    .trim();
  return title || null;
}

function extractArticleBylineNames(html: string, articleUrl: string | null = null): string[] {
  const names = new Set<string>();
  for (const match of html.matchAll(/<meta\s+(?:name|property)=["'](?:author|article:author|parsely-author)["']\s+content=["']([^"']+)["'][^>]*>/gi)) {
    const value = match[1]?.trim();
    if (value && !/^https?:\/\//i.test(value)) names.add(value);
  }
  for (const match of html.matchAll(/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    try {
      const nodes: Array<Record<string, unknown>> = [];
      flattenJsonLdNodes(JSON.parse(match[1]), nodes);
      for (const articleNode of primaryJsonLdArticleNodes(nodes, articleUrl)) {
        collectJsonLdAuthorFieldNames(articleNode.author, names);
        collectJsonLdAuthorFieldNames(articleNode.creator, names);
      }
    } catch {
      // Ignore malformed publisher metadata.
    }
  }
  if (articleUrl && /<h1\b/i.test(html)) {
    const existing = Array.from(names);
    if (existing.length === 0 || areAllPublicationBoilerplateAuthors(existing, articleUrl)) {
      const { document } = parseHTML(html);
      const siteName =
        document.querySelector('meta[property="og:site_name"]')?.getAttribute("content")?.trim() || null;
      const context = { siteName };
      if (existing.length === 0 || areAllPublicationBoilerplateAuthors(existing, articleUrl, context)) {
        const nearH1 = extractNearH1AuthorLinks(document, articleUrl, context);
        if (
          nearH1.length > 0 &&
          (existing.length === 0 ||
            nearH1.some((candidate) => !isPublicationDeskOrBoilerplateAuthor(candidate.name, articleUrl, context)))
        ) {
          names.clear();
          for (const candidate of nearH1) names.add(candidate.name);
        }
      }
    }
  }
  return Array.from(names);
}

async function hasTraditionalArchiveArticleByline(
  profileHtml: string,
  profileUrl: string,
  authorName: string,
  fetchImpl: FetchLike,
  throttleState: { nextAt: number; minIntervalMs: number },
  requestCounts: Record<string, number>
): Promise<{ url: string; title: string | null } | null> {
  const authorKey = normalizeNameKey(authorName);
  if (!authorKey) return null;
  const articlePaths = extractPreloadedContributorArticleUrls(profileHtml, 2);
  for (const articlePath of articlePaths) {
    let articleUrl: string;
    try {
      articleUrl = new URL(articlePath, profileUrl).toString();
    } catch {
      continue;
    }
    requestCounts.traditional_archive_article = (requestCounts.traditional_archive_article || 0) + 1;
    try {
      const article = await fetchTextWithThrottle(
        articleUrl,
        fetchImpl,
        throttleState,
        "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1"
      );
      if (article.status !== 200) continue;
      if (extractArticleBylineNames(article.text, articleUrl).some((name) => normalizeNameKey(name) === authorKey)) {
        return { url: articleUrl, title: extractArticleHtmlTitle(article.text) };
      }
    } catch {
      // Try the next archive item; failure remains fail-closed rather than positive evidence.
    }
  }
  return null;
}

async function fetchTraditionalSitemapSourceCandidates(
  source: TraditionalMediaSitemapSource,
  sourceIndex: number,
  options: {
    maxProfilesPerSource: number;
    minIntervalMs: number;
    fetchImpl: FetchLike;
    requestCounts: Record<string, number>;
    observedAt: string;
  }
): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const throttleState = { nextAt: 0, minIntervalMs: options.minIntervalMs };
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  options.requestCounts.traditional_sitemap = (options.requestCounts.traditional_sitemap || 0) + 1;
  let sitemap: { status: number; text: string };
  try {
    sitemap = await fetchTextWithThrottle(
      source.sitemapUrl,
      options.fetchImpl,
      throttleState,
      "application/xml, text/xml;q=0.9, */*;q=0.1"
    );
    if (sitemap.status !== 200) throw new Error(`traditional_sitemap_http_${sitemap.status}`);
  } catch (err) {
    return {
      candidates,
      rejected,
      errors: [`${source.sourceName}:${err instanceof Error ? err.message : "sitemap_fetch_failed"}`],
    };
  }
  const entries = parseSitemapUrlEntries(sitemap.text).slice(0, options.maxProfilesPerSource);
  async function processProfileEntry(entry: { url: string; lastmod: string | null }, index: number): Promise<void> {
    const rank = index + 1;
    const domain = normalizeHost(entry.url);
    const seedKey = `traditional_sitemap:${domain}:${entry.url.split("/").filter(Boolean).pop() || rank}`;
    options.requestCounts.traditional_profile = (options.requestCounts.traditional_profile || 0) + 1;
    let profile: { status: number; text: string };
    try {
      profile = await fetchTextWithThrottle(
        entry.url,
        options.fetchImpl,
        throttleState,
        "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1"
      );
      if (profile.status !== 200) throw new Error(`traditional_profile_http_${profile.status}`);
    } catch (err) {
      const reason = err instanceof Error ? err.message : "profile_fetch_failed";
      errors.push(`${source.sourceName}/${rank}:${reason}`);
      rejected.push({
        seed_key: seedKey,
        author_name: entry.url,
        primary_domain: domain,
        reason: "author_profile_fetch_failed",
        discovery_channel: "traditional_media_contributor_sitemap",
      });
      return;
    }
    const rawProfileAuthorName = extractTraditionalProfileAuthorName(profile.text, source.parser);
    const authorName = sanitizeAuthorDisplayName(rawProfileAuthorName, domain, source.sourceName);
    if (!authorName) {
      rejected.push({
        seed_key: seedKey,
        author_name: entry.url,
        primary_domain: domain,
        reason: "author_profile_name_missing",
        discovery_channel: "traditional_media_contributor_sitemap",
      });
      return;
    }
    let archiveBylineProof: { url: string; title: string | null } | null = null;
    if (source.parser !== "wordpress_author_at" && !extractJsonLdPersonDescription(profile.text)) {
      archiveBylineProof = await hasTraditionalArchiveArticleByline(
        profile.text,
        entry.url,
        authorName,
        options.fetchImpl,
        throttleState,
        options.requestCounts
      );
      if (!archiveBylineProof) {
        rejected.push({
          seed_key: seedKey,
          author_name: authorName,
          primary_domain: domain,
          reason: "author_profile_biography_missing",
          discovery_channel: "traditional_media_contributor_sitemap",
        });
        return;
      }
    }
    candidates.push({
      seed_key: seedKey,
      author_name: authorName,
      primary_domain: domain,
      primary_category: "traditional_media",
      discovery_channel: "traditional_media_contributor_sitemap",
      article_url: archiveBylineProof?.url || null,
      profile_url: entry.url,
      feed_url: null,
      original_rank: rank,
      topic: source.sourceName,
      observed_at: entry.lastmod || options.observedAt,
      evidence: [
        {
          kind: "author_archive",
          url: entry.url,
          canonical_url: entry.url,
          title: authorName,
          source_name: source.sourceName,
          original_rank: rank,
          observed_at: entry.lastmod || options.observedAt,
        },
        ...(archiveBylineProof
          ? [{
              kind: "catalog_article" as const,
              url: archiveBylineProof.url,
              canonical_url: archiveBylineProof.url,
              title: archiveBylineProof.title,
              source_name: source.sourceName,
              observed_at: entry.lastmod || options.observedAt,
            }]
          : []),
      ],
      input_priority: 30_000 + rank * TRADITIONAL_MEDIA_CONTRIBUTOR_SITEMAPS.length + sourceIndex,
    });
  }

  let nextEntryIndex = 0;
  async function profileWorker(): Promise<void> {
    while (nextEntryIndex < entries.length) {
      const index = nextEntryIndex;
      nextEntryIndex += 1;
      await processProfileEntry(entries[index], index);
    }
  }
  const profileConcurrency = Math.min(2, entries.length);
  await Promise.all(Array.from({ length: profileConcurrency }, () => profileWorker()));
  return { candidates, rejected, errors };
}

export async function fetchTraditionalMediaSitemapCandidates(options: {
  sources?: readonly TraditionalMediaSitemapSource[];
  maxProfilesPerSource?: number;
  minIntervalMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const sources = (options.sources || TRADITIONAL_MEDIA_CONTRIBUTOR_SITEMAPS).slice(0, 12);
  const maxProfilesPerSource = Math.max(1, Math.min(100, options.maxProfilesPerSource ?? 100));
  const minIntervalMs = Math.max(0, options.minIntervalMs ?? 150);
  const results = await Promise.all(
    sources.map((source, sourceIndex) =>
      fetchTraditionalSitemapSourceCandidates(source, sourceIndex, {
        maxProfilesPerSource,
        minIntervalMs,
        fetchImpl,
        requestCounts,
        observedAt,
      })
    )
  );
  return {
    candidates: results.flatMap((result) => result.candidates),
    rejected: results.flatMap((result) => result.rejected),
    errors: results.flatMap((result) => result.errors),
  };
}


export const XWORKMIND_ARTICLE_RANKING_SORTS = ["bookmarks", "likes", "quotes", "reposts"] as const;

function decodeXWorkMindFlightText(raw: string): string {
  try {
    return JSON.parse(`"${raw}"`) as string;
  } catch {
    return raw.replace(/\\u0026/g, "&").replace(/\\u0027/g, "'").replace(/\\"/g, '"').replace(/\\'/g, "'");
  }
}

interface XWorkMindRankingEntry {
  postId: string;
  handle: string;
  displayName: string;
  title: string;
  articleUrl: string;
}

export function parseXWorkMindArticleRankingEntries(html: string): XWorkMindRankingEntry[] {
  const postIds = Array.from(
    html.matchAll(/\[\\"\$\\",\\"li\\",\\"(\d{15,25})\\"/g),
    (match) => match[1]
  );
  const xLinks = Array.from(
    html.matchAll(/href\\":\\"https:\/\/x\.com\/([A-Za-z0-9_]+)\/status\/(\d{15,25})\\"/g),
    (match) => ({ handle: match[1], postId: match[2] })
  );
  const titles = Array.from(
    html.matchAll(/href\\":\\"\/en\/rankings\/articles\/overseas\/(\d{15,25})\\",\\"prefetch\\":false,\\"title\\":\\"(.*?)\\",\\"className\\":\\"line-clamp/g),
    (match) => ({ postId: match[1], title: decodeXWorkMindFlightText(match[2]) })
  );
  const authors = Array.from(
    html.matchAll(/\{\\"src\\":\\"https:\/\/pbs\.twimg\.com\/profile_images\/.*?\\"name\\":\\"(.*?)\\",\\"size\\":\\"xs\\".*?\}\],\[\\"\$\\",\\"\$L3d\\",null,\{\\"href\\":\\"\/en\/u\/([A-Za-z0-9_]+)\\"/gs),
    (match) => ({ displayName: decodeXWorkMindFlightText(match[1]), handle: match[2] })
  );
  const count = Math.min(postIds.length, xLinks.length, titles.length, authors.length);
  const entries: XWorkMindRankingEntry[] = [];
  for (let index = 0; index < count; index += 1) {
    if (postIds[index] !== xLinks[index].postId || postIds[index] !== titles[index].postId) continue;
    if (xLinks[index].handle.toLowerCase() !== authors[index].handle.toLowerCase()) continue;
    entries.push({
      postId: postIds[index],
      handle: xLinks[index].handle,
      displayName: authors[index].displayName,
      title: titles[index].title,
      articleUrl: `https://x.com/${xLinks[index].handle}/status/${postIds[index]}`,
    });
  }
  return entries;
}

export async function fetchXWorkMindArticleCandidates(options: {
  sorts?: readonly string[];
  maxEntriesPerSort?: number;
  minIntervalMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const sorts = (options.sorts || XWORKMIND_ARTICLE_RANKING_SORTS).slice(0, 6);
  const maxEntriesPerSort = Math.max(1, Math.min(100, options.maxEntriesPerSort ?? 100));
  const throttleState = { nextAt: 0, minIntervalMs: Math.max(0, options.minIntervalMs ?? 150) };
  const errors: string[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const byHandle = new Map<string, ColdStartCandidate & { evidence: ColdStartEvidence[] }>();

  for (const sort of sorts) {
    const url = `https://xworkmind.com/en/rankings/articles?sort=${encodeURIComponent(sort)}&zone=overseas`;
    requestCounts.xworkmind_ranking = (requestCounts.xworkmind_ranking || 0) + 1;
    let page: { status: number; text: string };
    try {
      page = await fetchTextWithThrottle(url, fetchImpl, throttleState, "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1");
      if (page.status !== 200) throw new Error(`xworkmind_http_${page.status}`);
    } catch (err) {
      errors.push(`${sort}:${err instanceof Error ? err.message : "xworkmind_fetch_failed"}`);
      continue;
    }
    const entries = parseXWorkMindArticleRankingEntries(page.text).slice(0, maxEntriesPerSort);
    entries.forEach((entry, index) => {
      const rank = index + 1;
      const handleKey = entry.handle.toLowerCase();
      const evidence: ColdStartEvidence = {
        kind: "xworkmind_article",
        url: entry.articleUrl,
        canonical_url: entry.articleUrl,
        title: entry.title,
        source_name: "XWorkMind Overseas Articles",
        original_rank: rank,
        topic: sort,
        observed_at: observedAt,
        content_kind: "x_article",
      };
      const existing = byHandle.get(handleKey);
      if (existing) {
        const sameArticleEvidence = existing.evidence.find((item) => item.canonical_url === evidence.canonical_url);
        if (sameArticleEvidence) {
          if (rank < (sameArticleEvidence.original_rank || Number.MAX_SAFE_INTEGER)) {
            sameArticleEvidence.original_rank = rank;
            sameArticleEvidence.topic = sort;
            sameArticleEvidence.observed_at = observedAt;
          }
        } else {
          const isBestRankedAppearance = rank < (existing.original_rank || Number.MAX_SAFE_INTEGER);
          if (existing.evidence.length < 5) {
            existing.evidence.push(evidence);
          } else if (isBestRankedAppearance) {
            let worstIndex = 0;
            let worstRank = -1;
            existing.evidence.forEach((item, index) => {
              const itemRank = item.original_rank || Number.MAX_SAFE_INTEGER;
              if (itemRank >= worstRank) {
                worstRank = itemRank;
                worstIndex = index;
              }
            });
            existing.evidence.splice(worstIndex, 1, evidence);
          }
        }
        existing.input_priority = Math.min(existing.input_priority, 25_000 + rank);
        if (rank < (existing.original_rank || Number.MAX_SAFE_INTEGER)) {
          existing.original_rank = rank;
          existing.topic = sort;
          existing.article_url = entry.articleUrl;
        }
        return;
      }
      byHandle.set(handleKey, {
        seed_key: `xworkmind:${handleKey}`,
        author_name: entry.displayName,
        primary_domain: "x.com",
        primary_category: "x_articles",
        discovery_channel: "xworkmind_article_rankings",
        article_url: entry.articleUrl,
        profile_url: `https://x.com/${encodeURIComponent(entry.handle)}`,
        feed_url: null,
        handle: entry.handle,
        original_rank: rank,
        topic: sort,
        observed_at: observedAt,
        evidence: [evidence],
        input_priority: 25_000 + rank,
      });
    });
  }
  return { candidates: Array.from(byHandle.values()), rejected, errors };
}



async function readXmlFeedPrefix(
  resp: Response,
  itemCloseTag: string,
  maxItems: number,
  rootCloseTag: string,
  maxChars = 4 * 1024 * 1024
): Promise<string> {
  if (!resp.body) return resp.text();
  const reader = resp.body.getReader();
  const decoder = new TextDecoder();
  let text = "";
  try {
    while (text.length < maxChars) {
      const { done, value } = await reader.read();
      if (done) break;
      text += decoder.decode(value, { stream: true });
      let seen = 0;
      let endIndex = -1;
      while (seen < maxItems) {
        const nextIndex = text.indexOf(itemCloseTag, endIndex + 1);
        if (nextIndex < 0) break;
        seen += 1;
        endIndex = nextIndex + itemCloseTag.length;
      }
      if (seen >= maxItems && endIndex > 0) {
        await reader.cancel().catch(() => undefined);
        return `${text.slice(0, endIndex)}\n${rootCloseTag}`;
      }
    }
    text += decoder.decode();
    return text.slice(0, maxChars);
  } finally {
    reader.releaseLock();
  }
}


function decodeHtmlEntities(value: string): string {
  const named: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: "\"", apos: "'", nbsp: " " };
  return value.replace(/&(#x?[0-9a-f]+|[a-z]+);/gi, (match, entity) => {
    const key = String(entity).toLowerCase();
    if (key[0] === "#") {
      const hex = key[1] === "x";
      const code = Number.parseInt(key.slice(hex ? 2 : 1), hex ? 16 : 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : match;
    }
    return named[key] ?? match;
  });
}

function readHtmlAttribute(tag: string, name: string): string | null {
  const match = tag.match(new RegExp(`${name}\\s*=\\s*(?:(["'])(.*?)\\1|([^\\s>]+))`, "i"));
  return match ? decodeHtmlEntities(match[2] || match[3] || "") : null;
}

function discoverFeedLinkFromHtml(html: string, pageUrl: string): string | null {
  for (const tag of html.match(/<link\b[^>]*>/gi) || []) {
    const rel = (readHtmlAttribute(tag, "rel") || "").toLowerCase().split(/\s+/);
    const type = (readHtmlAttribute(tag, "type") || "").toLowerCase();
    const href = readHtmlAttribute(tag, "href");
    if (!href || !rel.includes("alternate")) continue;
    if (type !== "application/rss+xml" && type !== "application/atom+xml") continue;
    return resolveFeedUrl(href, pageUrl);
  }
  return null;
}

const COLD_START_REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

async function fetchSafePublicHttp(
  fetchImpl: FetchLike,
  rawUrl: string,
  init: RequestInit,
  maxRedirects = 5
): Promise<Response> {
  const initial = validateSafePublicHttpUrl(rawUrl);
  if (!initial.ok) throw new Error(`unsafe_url_${initial.reason}`);
  let currentUrl = initial.url.toString();
  for (let redirectCount = 0; redirectCount <= maxRedirects; redirectCount += 1) {
    const response = await fetchImpl(currentUrl, { ...init, redirect: "manual" });
    if (!COLD_START_REDIRECT_STATUSES.has(response.status)) return response;
    const location = response.headers.get("location");
    if (!location) throw new Error("redirect_location_missing");
    const redirected = validateSafePublicHttpUrl(location, currentUrl);
    if (!redirected.ok) throw new Error(`unsafe_redirect_${redirected.reason}`);
    if (new URL(currentUrl).protocol === "https:" && redirected.url.protocol === "http:") {
      throw new Error("cleartext_redirect_blocked");
    }
    currentUrl = redirected.url.toString();
  }
  throw new Error("too_many_redirects");
}

function feedTitleProvesPersonalOwnership(feedTitle: string | null | undefined, authorName: string): boolean {
  const titleKey = normalizeNameKey(stripHtmlTags(feedTitle || ""));
  const authorKey = normalizeNameKey(authorName);
  if (!titleKey || !authorKey) return false;
  return titleKey === authorKey ||
    titleKey.startsWith(`${authorKey}:`) ||
    titleKey.startsWith(`${authorKey}'s `) ||
    titleKey.startsWith(`${authorKey} essays`) ||
    titleKey.startsWith(`${authorKey} blog`);
}

function homepageHasExactPersonOwnershipEvidence(html: string, authorName: string): boolean {
  const authorKey = normalizeNameKey(authorName);
  if (!html || !authorKey) return false;
  for (const tag of html.match(/<meta\b[^>]*>/gi) || []) {
    const name = (readHtmlAttribute(tag, "name") || readHtmlAttribute(tag, "property") || "").toLowerCase();
    const content = normalizeNameKey(decodeHtmlEntities(readHtmlAttribute(tag, "content") || ""));
    if (!content) continue;
    if (name === "author" && content === authorKey) return true;
    if ((name === "description" || name === "og:description") && content.includes(authorKey) && /\bblog|essays|writing|written by\b/.test(content)) return true;
  }
  for (const match of html.matchAll(/<a\b([^>]*)>([\s\S]*?)<\/a>/gi)) {
    const attrs = match[1] || "";
    const text = normalizeNameKey(stripHtmlTags(match[2] || ""));
    if (text !== authorKey) continue;
    const href = (readHtmlAttribute(`<a ${attrs}>`, "href") || "").toLowerCase();
    const rel = (readHtmlAttribute(`<a ${attrs}>`, "rel") || "").toLowerCase();
    const cls = (readHtmlAttribute(`<a ${attrs}>`, "class") || "").toLowerCase();
    if (rel.split(/\s+/).includes("author") || /(?:^|\/)(?:about|author)(?:[\/-]|$)/.test(href) || /author/.test(cls)) return true;
  }
  return false;
}

function stripHtmlTags(value: string): string {
  return decodeHtmlEntities(value.replace(/<[^>]+>/g, "")).replace(/\s+/g, " ").trim();
}

const COMMON_INDEPENDENT_FEED_PATHS = [
  "/feed/",
  "/feed",
  "/atom.xml",
  "/rss.xml",
  "/feed.xml",
  "/index.xml",
  "/blog/feed/",
] as const;

function wellKnownIndependentFeedCandidates(domain: string): string[] {
  const host = normalizeHost(domain);
  if (!host) return [];
  const rootCandidates = COMMON_INDEPENDENT_FEED_PATHS.map((path) => `https://${host}${path}`);
  const blogSubdomainCandidates = host.startsWith("blog.") ? [] : [`https://blog.${host}/feed/`, `https://blog.${host}/atom.xml`];
  return [...rootCandidates, ...blogSubdomainCandidates];
}

export async function fetchHackerBlogPostsCandidates(options: {
  maxEntries?: number;
  minIntervalMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  const fetchImpl = options.fetchImpl || fetch;
  const maxEntries = Math.max(1, Math.min(150, options.maxEntries ?? 150));
  const nowIso = options.nowIso || new Date().toISOString();
  const throttleState = { nextAt: 0, minIntervalMs: Math.max(0, options.minIntervalMs ?? 100) };
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  const pageCount = Math.ceil(maxEntries / 50);
  const rankedEntries: Array<{
    seedKey: string;
    authorName: string;
    domain: string;
    detailUrl: string;
    rank: number;
  }> = [];

  const reject = (entry: {
    seedKey: string;
    authorName: string;
    domain: string;
    rank?: number;
  }, reason: string) => {
    rejected.push({
      seed_key: entry.seedKey,
      author_name: entry.authorName,
      primary_domain: entry.domain,
      reason,
      discovery_channel: "hacker_blog_posts_personal_ranking",
    });
  };

  for (let page = 1; page <= pageCount && rankedEntries.length < maxEntries; page += 1) {
    const url = `https://hackerblogposts.com/blogs?kind=personal${page > 1 ? `&page=${page}` : ""}`;
    if (options.requestCounts) options.requestCounts.hacker_blog_posts = (options.requestCounts.hacker_blog_posts || 0) + 1;
    try {
      const { status, text } = await fetchTextWithThrottle(url, fetchImpl, throttleState, "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1");
      if (status !== 200) {
        errors.push(`page${page}:hacker_blog_posts_http_${status}`);
        continue;
      }
      for (const row of text.split("<tr>").slice(1)) {
        if (rankedEntries.length >= maxEntries) break;
        const rank = Number.parseInt((row.match(/<td class="num rank">(\d+)<\/td>/) || [])[1] || "", 10);
        const blogMatch = row.match(/<a class="blog-cell" href="\/blog\/([^"]+)"[\s\S]*?<span><strong>([\s\S]*?)<\/strong><small>([\s\S]*?)<\/small><\/span><\/a>/);
        if (!Number.isFinite(rank) || !blogMatch) continue;
        const authorName = stripHtmlTags(blogMatch[2] || "");
        const domain = normalizeHost(stripHtmlTags(blogMatch[3] || ""));
        const detailUrl = `https://hackerblogposts.com/blog/${blogMatch[1]}`;
        if (!authorName || !domain) {
          rejected.push({
            seed_key: `hacker-blog-posts:${domain || rank}`,
            author_name: authorName,
            primary_domain: domain,
            reason: "missing_identity_or_domain",
            discovery_channel: "hacker_blog_posts_personal_ranking",
          });
          continue;
        }
        rankedEntries.push({
          seedKey: `hacker-blog-posts:${domain}`,
          authorName,
          domain,
          detailUrl,
          rank,
        });
      }
    } catch (err) {
      errors.push(`page${page}:${err instanceof Error ? err.message : "fetch_failed"}`);
    }
  }

  const detailRows: Array<(typeof rankedEntries)[number] & { detailHtml?: string; detailFailure?: string }> = [];
  for (const entry of rankedEntries) {
    try {
      if (options.requestCounts) options.requestCounts.hacker_blog_post_details = (options.requestCounts.hacker_blog_post_details || 0) + 1;
      const detail = await fetchTextWithThrottle(entry.detailUrl, fetchImpl, throttleState, "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1");
      detailRows.push(detail.status === 200
        ? { ...entry, detailHtml: detail.text }
        : { ...entry, detailFailure: `hacker_blog_detail_http_${detail.status}` });
    } catch (err) {
      detailRows.push({
        ...entry,
        detailFailure: `hacker_blog_detail_${err instanceof Error && err.name === "TimeoutError" ? "timeout" : "fetch_failed"}`,
      });
    }
  }

  const addObservedName = (counts: Map<string, { display: string; count: number }>, rawName: string | null | undefined) => {
    const display = cleanIndependentBlogByline(String(rawName || ""));
    const key = normalizeNameKey(display);
    if (!display || !key || !looksLikePersonStyledTitle(display) || looksLikeOrganizationOrPublicationName(display, "")) return;
    const existing = counts.get(key);
    if (existing) existing.count += 1;
    else counts.set(key, { display, count: 1 });
  };

  const verified = await mapWithConcurrency(detailRows, 8, async (entry) => {
    try {
      if (entry.detailFailure) {
        return { rejection: { ...entry, reason: entry.detailFailure } };
      }
      const detailHtml = entry.detailHtml || "";
      const homepageMatch = detailHtml.match(/<a\b[^>]*class="[^"]*btn[^"]*primary[^"]*"[^>]*href="([^"]+)"[^>]*>/i)
        || detailHtml.match(/<a\b[^>]*href="([^"]+)"[^>]*class="[^"]*btn[^"]*primary[^"]*"[^>]*>/i);
      const feedMatch = detailHtml.match(/<a\b[^>]*href="([^"]+)"[^>]*>\s*RSS feed\s*<\/a>/i);
      const postHostMatch = detailHtml.match(/<h3 class="post-title"><a href="(https?:\/\/[^"]+)"/i);
      let homepageUrl = homepageMatch?.[1] || `https://${entry.domain}/`;
      if (postHostMatch) {
        try {
          const postUrl = new URL(postHostMatch[1]);
          const postHost = normalizeHost(postUrl.hostname);
          const domainCore = entry.domain.split(".")[0] || entry.domain;
          if (postHost && (postHost === entry.domain || postHost.endsWith(`.${entry.domain}`) || postHost.includes(domainCore))) {
            homepageUrl = postUrl.origin;
          }
        } catch {
          // Keep the documented homepage when the ranking detail link is malformed.
        }
      }
      let canonicalDomain = normalizeHost(homepageUrl) || entry.domain;
      const detailFeedUrl = feedMatch?.[1] ? resolveFeedUrl(feedMatch[1], entry.detailUrl) : null;

      let homepageHtml = "";
      let finalHomepageUrl = homepageUrl;
      try {
        if (options.requestCounts) options.requestCounts.hacker_blog_homepages = (options.requestCounts.hacker_blog_homepages || 0) + 1;
        const homepageResponse = await fetchSafePublicHttp(fetchImpl, homepageUrl, {
          headers: {
            Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
            "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
          },
          signal: AbortSignal.timeout(10000),
        });
        if (homepageResponse.status === 200) {
          homepageHtml = await homepageResponse.text();
          finalHomepageUrl = homepageResponse.url || homepageUrl;
          canonicalDomain = normalizeHost(finalHomepageUrl) || canonicalDomain;
        }
      } catch {
        // A documented feed can still be verified even when the homepage itself is temporarily unreachable.
      }
      let discoveredFeedUrl = homepageHtml ? discoverFeedLinkFromHtml(homepageHtml, finalHomepageUrl) : null;
      if (!discoveredFeedUrl && postHostMatch) {
        try {
          const postUrl = new URL(postHostMatch[1]);
          const firstPathSegment = postUrl.pathname.split("/").filter(Boolean)[0] || "";
          if (firstPathSegment && !/\.(?:html?|xml|php)$/i.test(firstPathSegment)) {
            const sectionUrl = `${postUrl.origin}/${firstPathSegment}/`;
            if (sectionUrl !== finalHomepageUrl) {
              if (options.requestCounts) options.requestCounts.hacker_blog_section_homepages = (options.requestCounts.hacker_blog_section_homepages || 0) + 1;
              const sectionResponse = await fetchSafePublicHttp(fetchImpl, sectionUrl, {
                headers: {
                  Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
                  "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
                },
                signal: AbortSignal.timeout(10000),
              });
              if (sectionResponse.status === 200) {
                discoveredFeedUrl = discoverFeedLinkFromHtml(await sectionResponse.text(), sectionResponse.url || sectionUrl);
              }
            }
          }
        } catch {
          // Section discovery is only a bounded feed-recall hint; feed evidence still decides.
        }
      }
      const explicitFeedCandidates = [detailFeedUrl, discoveredFeedUrl].filter((url): url is string => Boolean(url));
      const feedCandidates = Array.from(new Set([
        ...explicitFeedCandidates,
        ...(explicitFeedCandidates.length ? [] : wellKnownIndependentFeedCandidates(canonicalDomain)),
      ]));
      const rankedKey = normalizeNameKey(entry.authorName);
      const rankedTitleIsNatural = (
        looksLikePersonStyledTitle(entry.authorName) ||
        looksLikePersonalPseudonym(entry.authorName, canonicalDomain)
      ) && !looksLikeOrganizationOrPublicationName(entry.authorName, canonicalDomain);
      const homepageProvesRankedPerson = homepageHasExactPersonOwnershipEvidence(homepageHtml, entry.authorName);
      let verifiedName: string | null = null;
      let verifiedFeedUrl: string | null = null;
      let parsedVerifiedFeed: ReturnType<typeof parseCanonicalFeed> = null;
      let lastFeedFailure = feedCandidates.length ? "hacker_blog_feed_author_unverified" : "hacker_blog_feed_undocumented";
      for (const candidateFeedUrl of feedCandidates) {
        if (options.requestCounts) options.requestCounts.hacker_blog_feeds = (options.requestCounts.hacker_blog_feeds || 0) + 1;
        try {
          const feedResponse = await fetchSafePublicHttp(fetchImpl, candidateFeedUrl, {
            headers: {
              Accept: "application/rss+xml,application/atom+xml,application/json,application/xml,text/xml;q=0.9,*/*;q=0.1",
              "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
            },
            signal: AbortSignal.timeout(10000),
          });
          if (feedResponse.status !== 200) {
            lastFeedFailure = `hacker_blog_feed_http_${feedResponse.status}`;
            continue;
          }
          const parsed = parseCanonicalFeed(await feedResponse.text(), feedResponse.url || candidateFeedUrl, { maxEntries: 8 });
          if (!parsed) {
            lastFeedFailure = "hacker_blog_feed_unparseable";
            continue;
          }
          const observed = new Map<string, { display: string; count: number }>();
          addObservedName(observed, parsed.author_name);
          for (const item of parsed.entries || []) {
            const itemNames = new Map<string, string>();
            for (const rawName of [item.primary_author, ...(item.authors || [])]) {
              const display = cleanIndependentBlogByline(String(rawName || ""));
              const key = normalizeNameKey(display);
              if (display && key && !itemNames.has(key)) itemNames.set(key, display);
            }
            for (const display of itemNames.values()) addObservedName(observed, display);
          }
          const feedTitleMatchesRankedPerson = rankedTitleIsNatural && feedTitleProvesPersonalOwnership(parsed.title, entry.authorName);
          const observedRankedPerson = observed.has(rankedKey) || Array.from(observed.keys()).some((key) => key.startsWith(`${rankedKey} (`));
          const rankedEponymousDomainEvidence = rankedTitleIsNatural && personNameMatchesDomain(entry.authorName, canonicalDomain);
          const ownershipEvidenceNotContradicted = observed.size === 0 || observedRankedPerson;
          const rankedOwnershipEvidence = ownershipEvidenceNotContradicted && (
            feedTitleMatchesRankedPerson || homepageProvesRankedPerson || rankedEponymousDomainEvidence
          );
          if (
            rankedTitleIsNatural &&
            (observedRankedPerson || rankedOwnershipEvidence) &&
            (!looksLikePersonalPseudonym(entry.authorName, canonicalDomain) || personNameMatchesDomain(entry.authorName, canonicalDomain) || homepageProvesRankedPerson)
          ) {
            verifiedName = entry.authorName;
          } else {
            const sorted = [...observed.values()].sort((a, b) => b.count - a.count || a.display.localeCompare(b.display));
            const top = sorted[0];
            if (top && top.count >= 2 && (!sorted[1] || sorted[1].count < top.count)) {
              verifiedName = top.display;
            }
          }
          if (verifiedName) {
            verifiedFeedUrl = candidateFeedUrl;
            parsedVerifiedFeed = parsed;
            break;
          }
        } catch {
          lastFeedFailure = "hacker_blog_feed_fetch_failed";
        }
      }
      const feedVerificationFailed = !verifiedName || !verifiedFeedUrl || !parsedVerifiedFeed;
      if (feedVerificationFailed) {
        // The ranking itself is a personal-blog recall channel. A correct natural-person label plus
        // the documented homepage/article remains a valid bounded seed for runtime verification;
        // it is not admitted yet and must not be marked as having a verified subscription feed.
        // Publication/studio titles and pseudonyms do not get this fallback because they lack
        // natural-person evidence.
        const fallbackNaturalPerson = rankedTitleIsNatural && !looksLikePersonalPseudonym(entry.authorName, canonicalDomain);
        if (!fallbackNaturalPerson) {
          return { rejection: { ...entry, domain: canonicalDomain, reason: lastFeedFailure } };
        }
        verifiedName = entry.authorName;
        verifiedFeedUrl = null;
      }
      if (!verifiedName) {
        return { rejection: { ...entry, domain: canonicalDomain, reason: lastFeedFailure } };
      }
      const feedUrl: string | null = verifiedFeedUrl;

      return { candidate: {
        seed_key: entry.seedKey,
        author_name: verifiedName,
        primary_domain: canonicalDomain,
        primary_category: "independent_blog" as const,
        discovery_channel: "hacker_blog_posts_personal_ranking",
        homepage_url: finalHomepageUrl,
        article_url: postHostMatch?.[1] || null,
        feed_url: feedUrl,
        original_rank: entry.rank,
        observed_at: nowIso,
        evidence: [
          {
            kind: "curated_blog_ranking" as const,
            url: entry.detailUrl,
            title: entry.authorName,
            source_name: "Hacker Blog Posts personal blogs ranked by HN points",
            original_rank: entry.rank,
            observed_at: nowIso,
          },
          ...(feedUrl ? [{
            kind: "author_feed" as const,
            url: feedUrl,
            title: verifiedName,
            source_name: "Hacker Blog Posts documented site feed author verification",
            observed_at: nowIso,
          }] : []),
          ...(homepageProvesRankedPerson ? [{
            kind: "author_profile" as const,
            url: finalHomepageUrl,
            title: verifiedName,
            source_name: "Independent blog homepage exact author ownership evidence",
            observed_at: nowIso,
          }] : []),
        ],
        input_priority: 14_000 + entry.rank,
      } satisfies ColdStartCandidate };
    } catch (err) {
      return { rejection: {
        ...entry,
        reason: `hacker_blog_verification_${err instanceof Error && err.name === "TimeoutError" ? "timeout" : "fetch_failed"}`,
      } };
    }
  });

  for (const result of verified) {
    if ("candidate" in result && result.candidate) candidates.push(result.candidate);
    if ("rejection" in result && result.rejection) {
      reject(result.rejection, result.rejection.reason);
    }
  }
  return { candidates, rejected, errors };
}

export const KAGI_SMALL_WEB_FEED_URL = "https://kagi.com/smallweb/feed";

function cleanIndependentBlogByline(rawName: string): string {
  return rawName
    .trim()
    .replace(/^[^\s@]+@[^\s@]+\s+/, "")
    .replace(/\s+/g, " ")
    .trim();
}

interface CuratedArticleSourceConfig {
  key: "longreads" | "al_daily" | "flipboard";
  feedUrl: string;
  sourceName: string;
  discoveryChannel: string;
  primaryCategory: ColdStartCategory;
  priorityBase: number;
  articleUrlFromEntry: (entry: { url: string; content_html: string | null }) => string | null;
}

async function fetchCuratedArticleAuthorCandidates(
  config: CuratedArticleSourceConfig,
  options: {
    maxArticles?: number;
    fetchImpl?: FetchLike;
    requestCounts?: Record<string, number>;
    nowIso?: string;
  } = {}
) {
  const fetchImpl = options.fetchImpl || fetch;
  const defaultMaxArticles = config.key === "longreads" ? 25 : 20;
  const maxArticles = Math.max(1, Math.min(defaultMaxArticles, options.maxArticles ?? defaultMaxArticles));
  const nowIso = options.nowIso || new Date().toISOString();
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  const byAuthor = new Map<string, ColdStartCandidate>();

  if (options.requestCounts) options.requestCounts[`${config.key}_feed`] = (options.requestCounts[`${config.key}_feed`] || 0) + 1;
  try {
    const feedResponse = await fetchImpl(config.feedUrl, {
      headers: {
        Accept: "application/rss+xml,application/atom+xml,application/xml,text/xml;q=0.9,*/*;q=0.1",
        "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
      },
      signal: AbortSignal.timeout(15000),
    });
    if (feedResponse.status !== 200) {
      errors.push(`${config.key}_feed_http_${feedResponse.status}`);
      return { candidates, rejected, errors };
    }
    const parsed = parseCanonicalFeed(await feedResponse.text(), config.feedUrl, { maxEntries: maxArticles });
    if (!parsed) {
      errors.push(`${config.key}_invalid_feed`);
      return { candidates, rejected, errors };
    }
    const entries = parsed.entries.slice(0, maxArticles);
    const verifiedGroups = await mapWithConcurrency(entries, 5, async (entry, entryIndex) => {
      const outboundUrl = config.articleUrlFromEntry(entry);
      if (!outboundUrl) {
        return { rejections: [{
          seed_key: `${config.key}:missing:${entry.url}`,
          author_name: entry.title,
          primary_domain: normalizeHost(config.feedUrl),
          reason: `${config.key}_original_article_missing`,
          discovery_channel: config.discoveryChannel,
        }] satisfies ColdStartCandidateRejection[], candidates: [] as ColdStartCandidate[] };
      }
      const domain = normalizeHost(outboundUrl);
      try {
        if (options.requestCounts) options.requestCounts[`${config.key}_articles`] = (options.requestCounts[`${config.key}_articles`] || 0) + 1;
        const articleResponse = await fetchImpl(outboundUrl, {
          headers: {
            Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
            "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
          },
          signal: AbortSignal.timeout(12000),
        });
        if (articleResponse.status !== 200) {
          return { rejections: [{
            seed_key: `${config.key}:${domain}:${entry.url}`,
            author_name: entry.title,
            primary_domain: domain,
            reason: `${config.key}_article_http_${articleResponse.status}`,
            discovery_channel: config.discoveryChannel,
          }] satisfies ColdStartCandidateRejection[], candidates: [] as ColdStartCandidate[] };
        }
        const names = extractArticleBylineNames(await articleResponse.text(), outboundUrl)
          .flatMap((name) => splitMultiAuthorByline(name))
          .map((name) => name.trim())
          .filter((name, index, all) => all.indexOf(name) === index)
          .filter((name) => looksLikeNaturalPersonName(name) && !looksLikeOrganizationOrPublicationName(name, domain));
        if (names.length === 0) {
          return { rejections: [{
            seed_key: `${config.key}:${domain}:${entry.url}`,
            author_name: entry.title,
            primary_domain: domain,
            reason: `${config.key}_structured_author_missing`,
            discovery_channel: config.discoveryChannel,
          }] satisfies ColdStartCandidateRejection[], candidates: [] as ColdStartCandidate[] };
        }
        const rank = entryIndex + 1;
        return { rejections: [] as ColdStartCandidateRejection[], candidates: names.map((authorName) => ({
          seed_key: `${config.key}:${domain}:${normalizeNameKey(authorName)}`,
          author_name: authorName,
          primary_domain: domain,
          primary_category: config.primaryCategory,
          discovery_channel: config.discoveryChannel,
          article_url: outboundUrl,
          original_rank: rank,
          observed_at: nowIso,
          evidence: [{
            kind: "curated_article_recommendation" as const,
            url: outboundUrl,
            canonical_url: outboundUrl,
            title: entry.title,
            source_name: config.sourceName,
            original_rank: rank,
            observed_at: entry.published_at || nowIso,
            source_feed_url: config.feedUrl,
          }],
          input_priority: config.priorityBase + rank,
        } satisfies ColdStartCandidate)) };
      } catch {
        return { rejections: [{
          seed_key: `${config.key}:${domain}:${entry.url}`,
          author_name: entry.title,
          primary_domain: domain,
          reason: `${config.key}_article_fetch_incomplete`,
          discovery_channel: config.discoveryChannel,
        }] satisfies ColdStartCandidateRejection[], candidates: [] as ColdStartCandidate[] };
      }
    });
    for (const group of verifiedGroups) {
      rejected.push(...group.rejections);
      for (const candidate of group.candidates) {
        const key = candidate.seed_key;
        const existing = byAuthor.get(key);
        if (!existing) {
          byAuthor.set(key, candidate);
        } else {
          for (const evidence of candidate.evidence) {
            if (!existing.evidence.some((item) => item.url === evidence.url && item.kind === evidence.kind)) existing.evidence.push(evidence);
          }
          existing.input_priority = Math.min(existing.input_priority, candidate.input_priority);
        }
      }
    }
    candidates.push(...byAuthor.values());
  } catch (err) {
    errors.push(`${config.key}:${err instanceof Error ? err.message : "fetch_failed"}`);
  }
  return { candidates, rejected, errors };
}

export async function fetchLongreadsCandidates(options: {
  maxArticles?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  return fetchCuratedArticleAuthorCandidates({
    key: "longreads",
    feedUrl: "https://longreads.com/feed/",
    sourceName: "Longreads Editor's Picks",
    discoveryChannel: "longreads_editors_picks",
    primaryCategory: "independent_blog",
    priorityBase: 12_000,
    articleUrlFromEntry: (entry) => {
      const match = (entry.content_html || "").match(/<a[^>]+href="([^"]+)"[^>]*>\s*Read the story/i);
      return match ? decodeHtmlEntities(match[1]) : null;
    },
  }, options);
}

export async function fetchAlDailyCandidates(options: {
  maxArticles?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  return fetchCuratedArticleAuthorCandidates({
    key: "al_daily",
    feedUrl: "https://www.aldaily.com/feed/",
    sourceName: "Arts & Letters Daily",
    discoveryChannel: "al_daily_curated_links",
    primaryCategory: "independent_blog",
    priorityBase: 12_200,
    articleUrlFromEntry: (entry) => entry.url,
  }, options);
}

export async function fetchFlipboardCandidates(options: {
  maxArticles?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  return fetchCuratedArticleAuthorCandidates({
    key: "flipboard",
    feedUrl: "https://flipboard.com/@flipboard.rss",
    sourceName: "Flipboard editorial picks",
    discoveryChannel: "flipboard_editorial_picks",
    primaryCategory: "traditional_media",
    priorityBase: 10_000,
    articleUrlFromEntry: (entry) => entry.url,
  }, options);
}

export async function fetchBlogrollCandidates(options: {
  maxEntries?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  const fetchImpl = options.fetchImpl || fetch;
  const maxEntries = Math.max(1, Math.min(75, options.maxEntries ?? 75));
  const nowIso = options.nowIso || new Date().toISOString();
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  const seenDomains = new Set<string>();
  const url = "https://blogroll.org/";

  if (options.requestCounts) options.requestCounts.blogroll = (options.requestCounts.blogroll || 0) + 1;
  try {
    const response = await fetchImpl(url, {
      headers: { accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1" },
    });
    if (response.status !== 200) {
      errors.push(`blogroll_http_${response.status}`);
      return { candidates, rejected, errors };
    }
    const text = await response.text();
    const blocks = text.split('<article class="entry entry-website"').slice(1);
    const directoryEntries: Array<{ homepageUrl: string; title: string; description: string; domain: string; rank: number }> = [];
    for (const [index, block] of blocks.entries()) {
      const match = block.match(/<a class="entry-main" href="([^"]+)"[\s\S]*?<h1 class="entry-title">([\s\S]*?)<\/h1>[\s\S]*?<p class="entry-description">([\s\S]*?)<\/p>/);
      if (!match) continue;
      const homepageUrl = match[1].trim();
      const title = stripHtmlTags(match[2] || "");
      const description = stripHtmlTags(match[3] || "");
      const domain = normalizeHost(homepageUrl);
      if (!domain || seenDomains.has(domain)) continue;
      seenDomains.add(domain);
      const seedKey = `blogroll:${domain}`;
      if (!looksLikePersonStyledTitle(title) || !personNameMatchesDomain(title, domain) || looksLikeOrganizationOrPublicationName(title, domain)) {
        rejected.push({
          seed_key: seedKey,
          author_name: title || domain,
          primary_domain: domain,
          reason: "blogroll_title_not_verified_natural_person",
          discovery_channel: "blogroll_curated_directory",
        });
        continue;
      }
      directoryEntries.push({ homepageUrl, title, description, domain, rank: index + 1 });
      if (directoryEntries.length >= maxEntries) break;
    }

    const verified = await mapWithConcurrency(directoryEntries, 8, async (entry) => {
      const seedKey = `blogroll:${entry.domain}`;
      try {
        if (options.requestCounts) options.requestCounts.blogroll_sites = (options.requestCounts.blogroll_sites || 0) + 1;
        const homepageResponse = await fetchSafePublicHttp(fetchImpl, entry.homepageUrl, {
          headers: {
            Accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
            "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
          },
          signal: AbortSignal.timeout(10000),
        });
        if (homepageResponse.status !== 200) {
          return { rejection: {
            seed_key: seedKey,
            author_name: entry.title,
            primary_domain: entry.domain,
            reason: `blogroll_homepage_http_${homepageResponse.status}`,
            discovery_channel: "blogroll_curated_directory",
          } satisfies ColdStartCandidateRejection };
        }
        const homepageHtml = await homepageResponse.text();
        const feedUrl = discoverFeedLinkFromHtml(homepageHtml, homepageResponse.url || entry.homepageUrl);
        if (!feedUrl) {
          return { rejection: {
            seed_key: seedKey,
            author_name: entry.title,
            primary_domain: entry.domain,
            reason: "blogroll_feed_undiscovered",
            discovery_channel: "blogroll_curated_directory",
          } satisfies ColdStartCandidateRejection };
        }
        if (options.requestCounts) options.requestCounts.blogroll_feeds = (options.requestCounts.blogroll_feeds || 0) + 1;
        const feedResponse = await fetchSafePublicHttp(fetchImpl, feedUrl, {
          headers: {
            Accept: "application/rss+xml,application/atom+xml,application/xml,text/xml;q=0.9,*/*;q=0.1",
            "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
          },
          signal: AbortSignal.timeout(10000),
        });
        if (feedResponse.status !== 200) {
          return { rejection: {
            seed_key: seedKey,
            author_name: entry.title,
            primary_domain: entry.domain,
            reason: `blogroll_feed_http_${feedResponse.status}`,
            discovery_channel: "blogroll_curated_directory",
          } satisfies ColdStartCandidateRejection };
        }
        const parsed = parseCanonicalFeed(await feedResponse.text(), feedUrl, { maxEntries: 5 });
        const observedNames = new Set<string>();
        if (parsed?.author_name) observedNames.add(normalizeNameKey(parsed.author_name));
        for (const item of parsed?.entries || []) {
          if (item.primary_author) observedNames.add(normalizeNameKey(item.primary_author));
          for (const author of item.authors || []) observedNames.add(normalizeNameKey(author));
        }
        if (!parsed || !observedNames.has(normalizeNameKey(entry.title))) {
          return { rejection: {
            seed_key: seedKey,
            author_name: entry.title,
            primary_domain: entry.domain,
            reason: "blogroll_feed_author_mismatch",
            discovery_channel: "blogroll_curated_directory",
          } satisfies ColdStartCandidateRejection };
        }
        return { candidate: {
          seed_key: seedKey,
          author_name: entry.title,
          primary_domain: entry.domain,
          primary_category: "independent_blog" as const,
          discovery_channel: "blogroll_curated_directory",
          homepage_url: entry.homepageUrl,
          feed_url: feedUrl,
          original_rank: entry.rank,
          observed_at: nowIso,
          evidence: [
            {
              kind: "curated_blog_directory" as const,
              url,
              title: `${entry.title} — ${entry.description}`.slice(0, 300),
              source_name: "Ye Olde Blogroll manually curated directory",
              original_rank: entry.rank,
              observed_at: nowIso,
            },
            {
              kind: "author_feed" as const,
              url: feedUrl,
              title: entry.title,
              source_name: "Blogroll site feed author verification",
              observed_at: nowIso,
            },
          ],
          input_priority: 13_500 + entry.rank,
        } satisfies ColdStartCandidate };
      } catch (err) {
        return { rejection: {
          seed_key: seedKey,
          author_name: entry.title,
          primary_domain: entry.domain,
          reason: `blogroll_verification_${err instanceof Error && err.name === "TimeoutError" ? "timeout" : "fetch_failed"}`,
          discovery_channel: "blogroll_curated_directory",
        } satisfies ColdStartCandidateRejection };
      }
    });
    for (const result of verified) {
      if ("candidate" in result && result.candidate) candidates.push(result.candidate);
      if ("rejection" in result && result.rejection) rejected.push(result.rejection);
    }
  } catch (err) {
    errors.push(`blogroll:${err instanceof Error ? err.message : "fetch_failed"}`);
  }
  return { candidates, rejected, errors };
}

export async function fetchKagiSmallWebCandidates(options: {
  maxEntries?: number;
  maxAuthors?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const maxEntries = Math.max(1, Math.min(500, options.maxEntries ?? 500));
  const maxAuthors = Math.max(1, Math.min(500, options.maxAuthors ?? 300));
  const errors: string[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  requestCounts.kagi_small_web = (requestCounts.kagi_small_web || 0) + 1;
  let xml = "";
  try {
    const resp = await fetchImpl(KAGI_SMALL_WEB_FEED_URL, {
      headers: {
        Accept: "application/atom+xml, application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.1",
        "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
      },
      signal: AbortSignal.timeout(20000),
    } as RequestInit);
    if (!resp.ok) throw new Error(`kagi_small_web_http_${resp.status}`);
    xml = await readXmlFeedPrefix(resp, "</entry>", maxEntries, "</feed>");
  } catch (err) {
    return { candidates: [], rejected, errors: [err instanceof Error ? err.message : "kagi_small_web_fetch_failed"] };
  }
  const parsed = parseCanonicalFeed(xml, KAGI_SMALL_WEB_FEED_URL, { maxEntries });
  if (!parsed) return { candidates: [], rejected, errors: ["invalid_feed"] };

  const byAuthor = new Map<string, ColdStartCandidate>();
  for (const [entryIndex, entry] of parsed.entries.entries()) {
    const authorName = cleanIndependentBlogByline((entry.primary_author || entry.authors[0] || "").trim());
    const articleUrl = (entry.url || "").trim();
    if (!authorName || !articleUrl) continue;
    let host = "";
    let origin = "";
    try {
      const parsedUrl = new URL(articleUrl);
      host = parsedUrl.hostname.toLowerCase().replace(/^www\./, "");
      origin = parsedUrl.origin;
    } catch {
      continue;
    }
    const authorKey = `${host}:${normalizeNameKey(authorName)}`;
    const rank = entryIndex + 1;
    const evidence: ColdStartEvidence = {
      kind: "catalog_article",
      url: articleUrl,
      canonical_url: articleUrl,
      title: entry.title,
      source_name: "Kagi Small Web",
      original_rank: rank,
      observed_at: entry.published_at || observedAt,
      source_feed_url: KAGI_SMALL_WEB_FEED_URL,
      content_kind: "independent_blog",
    };
    const existing = byAuthor.get(authorKey);
    if (existing) {
      if (existing.evidence.length < 5 && !existing.evidence.some((item) => item.canonical_url === articleUrl)) {
        existing.evidence.push(evidence);
      }
      continue;
    }
    if (byAuthor.size >= maxAuthors) continue;
    byAuthor.set(authorKey, {
      seed_key: `kagi-small-web:${authorKey}`,
      author_name: authorName,
      primary_domain: host,
      primary_category: "independent_blog",
      discovery_channel: "kagi_small_web_feed",
      article_url: articleUrl,
      homepage_url: origin,
      feed_url: null,
      original_rank: rank,
      observed_at: entry.published_at || observedAt,
      evidence: [evidence],
      input_priority: 15_000 + rank,
    });
  }
  return { candidates: Array.from(byAuthor.values()), rejected, errors };
}

export const MEDIUM_COLD_START_TAGS = [
  "technology",
  "culture",
  "politics",
  "science",
  "business",
  "writing",
  "books",
  "history",
  "health",
  "education",
  "artificial-intelligence",
  "programming",
  "software-development",
  "machine-learning",
  "data-science",
  "cybersecurity",
  "startups",
  "entrepreneurship",
  "economics",
  "finance",
  "psychology",
  "philosophy",
  "society",
  "world",
  "climate-change",
  "environment",
  "space",
  "neuroscience",
  "medicine",
  "mental-health",
  "relationships",
  "parenting",
  "food",
  "travel",
  "art",
  "design",
  "film",
  "music",
  "sports",
  "true-crime",
  "literature",
  "fiction",
  "productivity",
  "self-improvement",
  "creativity",
  "leadership",
  "marketing",
  "ux",
  "architecture",
  "gaming",
] as const;

function mediumHandleFromArticleUrl(rawUrl: string): string | null {
  try {
    const url = new URL(rawUrl);
    if (url.hostname.toLowerCase() !== "medium.com") return null;
    const match = /^\/@([^/]+)\//i.exec(url.pathname);
    return match?.[1] || null;
  } catch {
    return null;
  }
}

function canonicalMediumArticleUrl(rawUrl: string): string {
  try {
    const url = new URL(rawUrl);
    url.search = "";
    url.hash = "";
    return url.toString();
  } catch {
    return rawUrl;
  }
}



function parseRetryAfterMs(headerValue: string | null): number {
  const raw = (headerValue || "").trim();
  if (!raw) return 0;
  const seconds = Number.parseFloat(raw);
  if (Number.isFinite(seconds)) return Math.max(0, seconds * 1000);
  const dateMs = Date.parse(raw);
  if (Number.isFinite(dateMs)) return Math.max(0, dateMs - Date.now());
  return 0;
}

async function fetchMediumOriginText(
  feedUrl: string,
  fetchImpl: FetchLike,
  requestCounts: Record<string, number>,
  throttleState: {
    nextAt: number;
    minIntervalMs: number;
    baseIntervalMs?: number;
    serverDirectedCooldown?: boolean;
    deadlineAtMs?: number;
  },
  requestCountKey = "medium_rss",
  accept = "application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.1"
): Promise<string> {
  let lastError: Error | null = null;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    if (throttleState.deadlineAtMs && Date.now() >= throttleState.deadlineAtMs) {
      throw new Error("medium_time_budget_exhausted");
    }
    if (throttleState.minIntervalMs > 0) {
      const waitMs = Math.max(0, throttleState.nextAt - Date.now());
      if (throttleState.deadlineAtMs && Date.now() + waitMs >= throttleState.deadlineAtMs) {
        throw new Error("medium_time_budget_exhausted");
      }
      if (waitMs > 0) await authorDelay(waitMs);
      if (throttleState.serverDirectedCooldown) {
        throttleState.minIntervalMs = throttleState.baseIntervalMs || throttleState.minIntervalMs;
        throttleState.serverDirectedCooldown = false;
      }
      throttleState.nextAt = Date.now() + throttleState.minIntervalMs;
    }
    const remainingBudgetMs = throttleState.deadlineAtMs ? throttleState.deadlineAtMs - Date.now() : 15_000;
    if (remainingBudgetMs <= 0) throw new Error("medium_time_budget_exhausted");
    requestCounts[requestCountKey] = (requestCounts[requestCountKey] || 0) + 1;
    const resp = await fetchImpl(feedUrl, {
      headers: {
        Accept: accept,
        "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
      },
      signal: AbortSignal.timeout(Math.min(15_000, remainingBudgetMs)),
    } as RequestInit);
    if (resp.ok) {
      if (throttleState.baseIntervalMs) {
        throttleState.minIntervalMs = throttleState.serverDirectedCooldown
          ? throttleState.baseIntervalMs
          : Math.max(
              throttleState.baseIntervalMs,
              Math.floor(throttleState.minIntervalMs * 0.85)
            );
      }
      throttleState.serverDirectedCooldown = false;
      return resp.text();
    }
    lastError = new Error(`medium_http_${resp.status}`);
    if (resp.status === 429 || resp.status >= 500) {
      const retryAfterMs = parseRetryAfterMs(resp.headers.get("retry-after"));
      const minimumRetryMs = throttleState.baseIntervalMs ? Math.max(250, throttleState.baseIntervalMs * 2) : 1000;
      const exponentialRetryMs = Math.min(30_000, Math.max(throttleState.minIntervalMs * 2, minimumRetryMs));
      throttleState.minIntervalMs = Math.max(exponentialRetryMs, retryAfterMs);
      throttleState.serverDirectedCooldown = retryAfterMs > exponentialRetryMs;
      throttleState.nextAt = Date.now() + throttleState.minIntervalMs;
    }
    if ((resp.status !== 429 && resp.status < 500) || attempt === 1) break;
  }
  throw lastError || new Error("medium_fetch_failed");
}

export async function fetchMediumTagCandidates(options: {
  tags?: readonly string[];
  maxTags?: number;
  minIntervalMs?: number;
  maxDurationMs?: number;
  maxConsecutiveRateLimitedTags?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const maxTags = Math.max(1, Math.min(150, options.maxTags ?? 100));
  const tagQueue = (options.tags || MEDIUM_COLD_START_TAGS).slice(0, maxTags);
  const seenTags = new Set(tagQueue.map((tag) => tag.toLowerCase()));
  // Medium tolerates only low-rate feed polling from one isolate. Five seconds is
  // deliberately conservative; the queue-backed harvest can spend minutes here without
  // holding an HTTP request open.
  const defaultMinIntervalMs = 5_000;
  const throttleState: {
    nextAt: number;
    minIntervalMs: number;
    baseIntervalMs?: number;
    serverDirectedCooldown?: boolean;
    deadlineAtMs?: number;
  } = { nextAt: 0, minIntervalMs: Math.max(0, options.minIntervalMs ?? defaultMinIntervalMs), baseIntervalMs: Math.max(0, options.minIntervalMs ?? defaultMinIntervalMs) };
  const errors: string[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const byHandle = new Map<string, ColdStartCandidate>();
  let inputPriority = 20_000;
  const startedAtMs = Date.now();
  // Medium is a slow, rate-limited free origin. The harvest is queue-backed, so prefer
  // truthful bounded completion over a two-minute partial result; the origin circuit still
  // stops persistent 429/5xx pressure.
  const maxDurationMs = Math.max(1000, options.maxDurationMs ?? 600_000);
  throttleState.deadlineAtMs = startedAtMs + maxDurationMs;
  const maxConsecutiveRateLimitedTags = Math.max(1, options.maxConsecutiveRateLimitedTags ?? 3);
  let consecutiveRateLimitedTags = 0;

  for (let tagIndex = 0; tagIndex < tagQueue.length && tagIndex < maxTags; tagIndex += 1) {
    if (Date.now() - startedAtMs >= maxDurationMs) {
      errors.push("medium_time_budget_exhausted");
      break;
    }
    const tag = tagQueue[tagIndex];
    const feedUrl = `https://medium.com/feed/tag/${encodeURIComponent(tag)}`;
    let xml = "";
    try {
      xml = await fetchMediumOriginText(feedUrl, fetchImpl, requestCounts, throttleState);
    } catch (err) {
      const message = err instanceof Error ? err.message : "fetch_failed";
      errors.push(`${tag}:${message}`);
      if (message === "medium_time_budget_exhausted") break;
      if (/medium_http_(429|5\d\d)/.test(message)) {
        consecutiveRateLimitedTags += 1;
        if (consecutiveRateLimitedTags >= maxConsecutiveRateLimitedTags) {
          errors.push("medium_origin_rate_limit_circuit_open");
          break;
        }
      }
      continue;
    }
    consecutiveRateLimitedTags = 0;
    const parsed = parseCanonicalFeed(xml, feedUrl, { maxEntries: 25 });
    if (!parsed) {
      errors.push(`${tag}:invalid_feed`);
      continue;
    }
    for (const entry of parsed.entries) {
      for (const relatedTag of entry.categories || []) {
        const cleanTag = relatedTag.trim().toLowerCase();
        if (!/^[a-z0-9][a-z0-9-]{1,48}$/.test(cleanTag) || seenTags.has(cleanTag)) continue;
        seenTags.add(cleanTag);
        if (tagQueue.length < maxTags) tagQueue.push(cleanTag);
      }
    }
    for (const [index, entry] of parsed.entries.entries()) {
      const authorName = (entry.primary_author || entry.authors[0] || "").trim();
      const handle = mediumHandleFromArticleUrl(entry.url);
      const articleUrl = canonicalMediumArticleUrl(entry.url);
      const seedKey = `medium:${handle || "unknown"}:${normalizeNameKey(authorName)}`;
      if (!authorName || !handle) {
        rejected.push({
          seed_key: seedKey,
          author_name: authorName || entry.title,
          primary_domain: "medium.com",
          reason: "missing_verified_medium_profile_or_byline",
          discovery_channel: "medium_tag_rss",
        });
        continue;
      }
      const profileUrl = `https://medium.com/@${encodeURIComponent(handle)}`;
      const rank = index + 1;
      const candidate: ColdStartCandidate = {
        seed_key: seedKey,
        author_name: authorName,
        primary_domain: "medium.com",
        primary_category: "medium",
        discovery_channel: "medium_tag_rss",
        article_url: articleUrl,
        profile_url: profileUrl,
        feed_url: `https://medium.com/feed/@${encodeURIComponent(handle)}`,
        handle,
        original_rank: rank,
        topic: tag,
        observed_at: observedAt,
        evidence: [
          {
            kind: "catalog_article",
            url: articleUrl,
            canonical_url: articleUrl,
            title: entry.title,
            source_name: `Medium ${tag} tag RSS`,
            original_rank: rank,
            topic: tag,
            observed_at: entry.published_at || observedAt,
            source_feed_url: feedUrl,
          },
          {
            kind: "author_feed",
            url: `https://medium.com/feed/@${encodeURIComponent(handle)}`,
            title: authorName,
          },
        ],
        input_priority: inputPriority,
      };
      inputPriority += 1;
      const existing = byHandle.get(handle.toLowerCase());
      if (!existing) {
        byHandle.set(handle.toLowerCase(), candidate);
      } else {
        existing.evidence.push(...candidate.evidence);
        if ((candidate.original_rank || 999) < (existing.original_rank || 999)) {
          existing.original_rank = candidate.original_rank;
          existing.topic = candidate.topic;
          existing.article_url = candidate.article_url;
        }
      }
    }
  }
  return { candidates: Array.from(byHandle.values()), rejected, errors };
}

type MediumEditorialAnchorState = {
  authorName: string;
  profileUrl: string;
  handle: string;
};

function mediumProfileIdentityFromUrl(rawUrl: string): { profileUrl: string; handle: string } | null {
  try {
    const url = new URL(rawUrl);
    const host = url.hostname.toLowerCase().replace(/^www\./, "");
    if (host === "medium.com") {
      const match = /^\/@([^/]+)\/?$/i.exec(url.pathname);
      if (!match?.[1]) return null;
      const handle = decodeURIComponent(match[1]).trim();
      return handle ? { profileUrl: `https://medium.com/@${encodeURIComponent(handle)}`, handle } : null;
    }
    if (host.endsWith(".medium.com") && (url.pathname === "/" || url.pathname === "")) {
      const handle = host.slice(0, -".medium.com".length).trim();
      return handle ? { profileUrl: `https://${host}/`, handle } : null;
    }
    return null;
  } catch {
    return null;
  }
}

function isMediumEditorialArticleUrl(rawUrl: string): boolean {
  try {
    const url = new URL(rawUrl);
    const host = url.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "medium.com" && !host.endsWith(".medium.com")) return false;
    const finalSegment = url.pathname.split("/").filter(Boolean).pop() || "";
    return /-[0-9a-f]{10,}$/i.test(finalSegment);
  } catch {
    return false;
  }
}

export async function fetchMediumEditorialCandidates(options: {
  tags?: readonly string[];
  maxTags?: number;
  minIntervalMs?: number;
  maxDurationMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}): Promise<{ candidates: ColdStartCandidate[]; rejected: ColdStartCandidateRejection[]; errors: string[] }> {
  const fetchImpl = options.fetchImpl || fetch;
  const requestCounts = options.requestCounts || {};
  const observedAt = options.nowIso || new Date().toISOString();
  const tagQueue = (options.tags || MEDIUM_COLD_START_TAGS).slice(0, Math.max(1, Math.min(40, options.maxTags ?? 15)));
  const baseIntervalMs = Math.max(0, options.minIntervalMs ?? 5_000);
  const throttleState = {
    nextAt: 0,
    minIntervalMs: baseIntervalMs,
    baseIntervalMs,
    serverDirectedCooldown: false,
    deadlineAtMs: Date.now() + Math.max(1000, options.maxDurationMs ?? 180_000),
  };
  const candidatesByHandle = new Map<string, ColdStartCandidate>();
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  let inputPriority = 10_000;

  for (const tag of tagQueue) {
    const pageUrl = `https://api.medium.com/tag/${encodeURIComponent(tag)}`;
    let html = "";
    try {
      html = await fetchMediumOriginText(pageUrl, fetchImpl, requestCounts, throttleState, "medium_topic_html", "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1");
    } catch (err) {
      const message = err instanceof Error ? err.message : "fetch_failed";
      errors.push(`${tag}:${message}`);
      if (message === "medium_time_budget_exhausted") break;
      continue;
    }

    const { document } = parseHTML(html);
    const states = new Map<string, MediumEditorialAnchorState>();
    let rank = 0;
    for (const anchor of Array.from(document.querySelectorAll("a[href]"))) {
      const rawHref = anchor.getAttribute("href") || "";
      let absolute: URL;
      try {
        absolute = new URL(rawHref, pageUrl);
      } catch {
        continue;
      }
      const sourceMatch = /topic_portal---(popular_stories|selected_stories)---/i.exec(absolute.searchParams.get("source") || "");
      if (!sourceMatch) continue;
      const section = sourceMatch[1].toLowerCase() === "popular_stories" ? "popular_this_week" : "selected_by_medium";
      const identity = mediumProfileIdentityFromUrl(absolute.toString());
      if (identity) {
        const text = (anchor.textContent || "").replace(/\s+/g, " ").trim();
        const previous = states.get(section);
        if (!previous || text) {
          states.set(section, {
            authorName: text || previous?.authorName || "",
            profileUrl: identity.profileUrl,
            handle: identity.handle,
          });
        }
        continue;
      }
      if (!isMediumEditorialArticleUrl(absolute.toString())) continue;
      const author = states.get(section);
      const articleUrl = canonicalMediumArticleUrl(absolute.toString());
      const title = ((anchor.querySelector("h2")?.textContent || anchor.textContent || "")).replace(/\s+/g, " ").trim();
      rank += 1;
      if (!author?.authorName || !author.handle) {
        rejected.push({
          seed_key: `medium-editorial:${tag}:${rank}`,
          author_name: title || articleUrl,
          primary_domain: "medium.com",
          reason: "missing_editorial_author_identity",
          discovery_channel: "medium_editorial_curation",
        });
        continue;
      }
      const seedKey = `medium-editorial:${author.handle.toLowerCase()}`;
      const candidate: ColdStartCandidate = {
        seed_key: seedKey,
        author_name: author.authorName,
        primary_domain: "medium.com",
        primary_category: "medium",
        discovery_channel: "medium_editorial_curation",
        article_url: articleUrl,
        profile_url: author.profileUrl,
        feed_url: `https://medium.com/feed/@${encodeURIComponent(author.handle)}`,
        handle: author.handle,
        original_rank: rank,
        topic: tag,
        observed_at: observedAt,
        evidence: [
          {
            kind: "catalog_article",
            url: articleUrl,
            canonical_url: articleUrl,
            title,
            source_name: section === "popular_this_week" ? "Medium Popular This Week" : "Selected by Medium",
            source_category: "medium",
            original_rank: rank,
            topic: tag,
            observed_at: observedAt,
            source_feed_url: pageUrl,
          },
          {
            kind: "author_feed",
            url: `https://medium.com/feed/@${encodeURIComponent(author.handle)}`,
            title: author.authorName,
          },
        ],
        input_priority: inputPriority,
      };
      inputPriority += 1;
      const existing = candidatesByHandle.get(author.handle.toLowerCase());
      if (!existing) {
        candidatesByHandle.set(author.handle.toLowerCase(), candidate);
      } else {
        existing.evidence.push(...candidate.evidence);
        if ((candidate.original_rank || 999) < (existing.original_rank || 999)) {
          existing.original_rank = candidate.original_rank;
          existing.topic = candidate.topic;
          existing.article_url = candidate.article_url;
        }
      }
    }
  }

  return { candidates: Array.from(candidatesByHandle.values()), rejected, errors };
}

export async function fetchSubstackReadsCandidates(options: {
  maxEntries?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  const fetchImpl = options.fetchImpl || fetch;
  const maxEntries = Math.max(1, Math.min(20, options.maxEntries ?? 20));
  const nowIso = options.nowIso || new Date().toISOString();
  const feedUrl = "https://post.substack.com/feed";
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  const byAuthor = new Map<string, ColdStartCandidate>();

  if (options.requestCounts) options.requestCounts.substack_reads_feed = (options.requestCounts.substack_reads_feed || 0) + 1;
  try {
    const response = await fetchImpl(feedUrl, {
      headers: {
        Accept: "application/rss+xml,application/atom+xml,application/xml,text/xml;q=0.9,*/*;q=0.1",
        "User-Agent": "ReaderPod/1.0 author-cold-start-audit",
      },
      signal: AbortSignal.timeout(15000),
    });
    if (response.status !== 200) {
      errors.push(`substack_reads_http_${response.status}`);
      return { candidates, rejected, errors };
    }
    const parsed = parseCanonicalFeed(await response.text(), feedUrl, { maxEntries: maxEntries });
    if (!parsed) {
      errors.push("substack_reads_invalid_feed");
      return { candidates, rejected, errors };
    }
    for (const [index, entry] of parsed.entries.entries()) {
      const authorName = (entry.primary_author || entry.authors[0] || "").trim();
      const seedKey = `substack-reads:${normalizeNameKey(authorName || entry.title)}`;
      if (!authorName || normalizeNameKey(authorName) === "substack" || !looksLikeNaturalPersonName(authorName) || looksLikeOrganizationOrPublicationName(authorName, "post.substack.com")) {
        rejected.push({
          seed_key: seedKey,
          author_name: authorName || entry.title,
          primary_domain: "post.substack.com",
          reason: "substack_reads_missing_natural_person_byline",
          discovery_channel: "substack_reads_official_curation",
        });
        continue;
      }
      // Links inside the editorial body often point to subjects, interviewees, or
      // participating publications rather than the bylined writer. Do not infer a
      // Substack profile handle from those weak links; downstream identity verification
      // must establish the author's own publication/profile independently.
      // `post.substack.com` is Substack's own editorial publication hosting guest posts; it is
      // never the guest writer's own home. Resolve the writer's identity evidence from the
      // article's JSON-LD author profile (`https://substack.com/@handle`) and, when available,
      // the writer's primary publication host so downstream enrichment starts on the correct
      // domain. Resolution failure is truthful incompleteness, not evidence against the writer.
      let handle: string | null = null;
      let primaryDomain = "post.substack.com";
      let profileUrl: string | null = null;
      try {
        const articleResponse = await fetchImpl(entry.url, {
          headers: { "User-Agent": "ReaderPod/1.0 author-cold-start-audit" },
          signal: AbortSignal.timeout(15000),
        });
        if (options.requestCounts) options.requestCounts.substack_reads_article = (options.requestCounts.substack_reads_article || 0) + 1;
        if (articleResponse.status === 200) {
          const articleHtml = await articleResponse.text();
          // JSON-LD on post.substack.com attributes the editorial host `@substack`, never the
          // guest writer. The writer's own profile only appears inside the contributor bio box
          // ("A guest post by ..."), so scope handle extraction to that region; body links to
          // subjects/interviewees must never be treated as identity evidence.
          const bioMatch = articleHtml.match(/post-contributor-bio[\s\S]{0,20000}?post-contributor-bio-end|post-contributor-bio[\s\S]{0,20000}/i);
          const scope = bioMatch ? bioMatch[0].slice(0, 20000) : "";
          const handleMatch = scope.match(/https?:\/\/substack\.com\/@([a-z0-9][a-z0-9-]{2,60})/i);
          if (handleMatch && handleMatch[1].toLowerCase() !== "substack") {
            handle = handleMatch[1].toLowerCase();
            profileUrl = `https://substack.com/@${handle}`;
          }
        }
      } catch {
        // resolution best-effort only
      }
      if (handle && profileUrl) {
        try {
          const profileResponse = await fetchImpl(profileUrl, {
            headers: { "User-Agent": "ReaderPod/1.0 author-cold-start-audit" },
            signal: AbortSignal.timeout(15000),
          });
          if (options.requestCounts) options.requestCounts.substack_reads_profile = (options.requestCounts.substack_reads_profile || 0) + 1;
          if (profileResponse.status === 200) {
            const profileHtml = await profileResponse.text();
            const primaryIdx = profileHtml.indexOf('"primaryPublication":{');
            if (primaryIdx >= 0) {
              const primarySlice = profileHtml.slice(primaryIdx, primaryIdx + 2000);
              const endIdx = primarySlice.indexOf("}}");
              const objectSlice = endIdx > 0 ? primarySlice.slice(0, endIdx) : primarySlice;
              const subdomainMatch = objectSlice.match(/"subdomain":"([^"]+)"/);
              const customMatch = objectSlice.match(/"custom_domain":"([^"]+)"/);
              if (subdomainMatch) {
                const customDomain = customMatch ? customMatch[1].replace(/^www\./, "") : null;
                primaryDomain = customDomain || `${subdomainMatch[1]}.substack.com`;
              }
            }
          }
        } catch {
          // resolution best-effort only
        }
      }
      const rank = index + 1;
      const candidate: ColdStartCandidate = {
        seed_key: `substack-reads:${normalizeNameKey(authorName)}`,
        author_name: authorName,
        primary_domain: primaryDomain,
        primary_category: "substack",
        discovery_channel: "substack_reads_official_curation",
        article_url: entry.url,
        profile_url: profileUrl,
        handle,
        original_rank: rank,
        observed_at: nowIso,
        evidence: [{
          kind: "curated_article_recommendation",
          url: entry.url,
          canonical_url: entry.url,
          title: entry.title,
          source_name: "The Substack Post / Substack Reads official curation",
          original_rank: rank,
          observed_at: entry.published_at || nowIso,
          source_feed_url: feedUrl,
        }],
        input_priority: 9_000 + rank,
      };
      const key = candidate.seed_key;
      const existing = byAuthor.get(key);
      if (!existing) byAuthor.set(key, candidate);
      else if (!existing.evidence.some((item) => item.url === entry.url)) existing.evidence.push(candidate.evidence[0]);
    }
    candidates.push(...byAuthor.values());
  } catch (err) {
    errors.push(`substack_reads:${err instanceof Error ? err.message : "fetch_failed"}`);
  }
  return { candidates, rejected, errors };
}

interface BlueskyVerification {
  verifiedStatus?: unknown;
}

interface BlueskyActor {
  did?: unknown;
  handle?: unknown;
  displayName?: unknown;
  description?: unknown;
  verification?: BlueskyVerification;
}

interface BlueskyStarterPack {
  uri?: unknown;
  record?: {
    name?: unknown;
    description?: unknown;
    list?: unknown;
  };
  creator?: BlueskyActor;
}

interface BlueskyListResponse {
  items?: Array<{ subject?: BlueskyActor }>;
  cursor?: unknown;
}

function blueskyActorIsVerified(starterPack: BlueskyStarterPack): boolean {
  return starterPack.creator?.verification?.verifiedStatus === "valid";
}

export async function fetchBlueskyStarterPackCandidates(options: {
  maxEntries?: number;
  minIntervalMs?: number;
  fetchImpl?: FetchLike;
  requestCounts?: Record<string, number>;
  nowIso?: string;
} = {}) {
  const fetchImpl = options.fetchImpl || fetch;
  const maxEntries = Math.max(1, Math.min(200, options.maxEntries ?? 100));
  const nowIso = options.nowIso || new Date().toISOString();
  const throttleState = { nextAt: 0, minIntervalMs: Math.max(0, options.minIntervalMs ?? 100) };
  const candidates: ColdStartCandidate[] = [];
  const rejected: ColdStartCandidateRejection[] = [];
  const errors: string[] = [];
  const byHandle = new Map<string, ColdStartCandidate>();
  const selectedPacks: BlueskyStarterPack[] = [];
  const seenLists = new Set<string>();
  const queries = ["news journalists", "reporters", "journalists"];

  for (const query of queries) {
    if (selectedPacks.length >= 5) break;
    const searchUrl = `https://public.api.bsky.app/xrpc/app.bsky.graph.searchStarterPacks?q=${encodeURIComponent(query)}&limit=8`;
    if (options.requestCounts) options.requestCounts.bluesky_api = (options.requestCounts.bluesky_api || 0) + 1;
    try {
      const { status, text } = await fetchTextWithThrottle(searchUrl, fetchImpl, throttleState, "application/json");
      if (status !== 200) {
        errors.push(`bluesky_search_${query.replace(/\s+/g, "_")}_http_${status}`);
        continue;
      }
      const payload = JSON.parse(text) as { starterPacks?: BlueskyStarterPack[] };
      for (const starterPack of payload.starterPacks || []) {
        const listUri = String(starterPack.record?.list || "");
        const packText = `${starterPack.record?.name || ""} ${starterPack.record?.description || ""}`.toLowerCase();
        const creatorHandle = normalizeHost(String(starterPack.creator?.handle || ""));
        if (!listUri || seenLists.has(listUri)) continue;
        if (!blueskyActorIsVerified(starterPack) || !creatorHandle || creatorHandle.endsWith(".bsky.social")) continue;
        if (!/(journalist|reporter|newsroom|news team|news writers?)/.test(packText)) continue;
        seenLists.add(listUri);
        selectedPacks.push(starterPack);
        if (selectedPacks.length >= 5) break;
      }
    } catch (err) {
      errors.push(`bluesky_search:${err instanceof Error ? err.message : "fetch_failed"}`);
    }
  }

  const perPackLimit = Math.max(1, Math.ceil(maxEntries / Math.max(1, selectedPacks.length)));
  for (const starterPack of selectedPacks) {
    if (byHandle.size >= maxEntries) break;
    const listUri = String(starterPack.record?.list || "");
    const creatorDomain = normalizeHost(String(starterPack.creator?.handle || ""));
    // A journalist's personal handle domain (for example mikehixenbaugh.com curating the NBC
    // pack) is never publisher evidence for other members. Only an organization-run creator
    // account (nbcnews.com curating its own newsroom pack) may lend its domain, and a member's
    // own custom handle domain always outranks either inference.
    const creatorDisplayName = String(starterPack.creator?.displayName || "").trim();
    const creatorIsOrganization = Boolean(creatorDisplayName) && (
      !looksLikeNaturalPersonName(creatorDisplayName)
      || looksLikeOrganizationOrPublicationName(creatorDisplayName, creatorDomain)
    );
    const publisherDomain = creatorIsOrganization ? creatorDomain : "";
    const packName = String(starterPack.record?.name || "Bluesky Starter Pack");
    let packCount = 0;
    let cursor = "";
    for (let page = 0; page < 2 && byHandle.size < maxEntries && packCount < perPackLimit; page += 1) {
      const listUrl = `https://public.api.bsky.app/xrpc/app.bsky.graph.getList?list=${encodeURIComponent(listUri)}&limit=100${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`;
      if (options.requestCounts) options.requestCounts.bluesky_api = (options.requestCounts.bluesky_api || 0) + 1;
      try {
        const { status, text } = await fetchTextWithThrottle(listUrl, fetchImpl, throttleState, "application/json");
        if (status !== 200) {
          errors.push(`bluesky_list_http_${status}`);
          break;
        }
        const payload = JSON.parse(text) as BlueskyListResponse;
        for (const item of payload.items || []) {
          if (byHandle.size >= maxEntries || packCount >= perPackLimit) break;
          const subject = item.subject || {};
          const handle = String(subject.handle || "").trim().toLowerCase();
          const displayName = String(subject.displayName || "").trim();
          const seedKey = `bluesky:${handle || normalizeNameKey(displayName)}`;
          if (!handle || !displayName || !looksLikeNaturalPersonName(displayName) || looksLikeOrganizationOrPublicationName(displayName, publisherDomain)) {
            rejected.push({
              seed_key: seedKey,
              author_name: displayName || handle || packName,
              primary_domain: publisherDomain,
              reason: "bluesky_starter_pack_subject_not_verified_natural_person",
              discovery_channel: "bluesky_starter_packs",
            });
            continue;
          }
          if (byHandle.has(handle)) continue;
          packCount += 1;
          const rank = byHandle.size + 1;
          const memberDomain = handle.endsWith(".bsky.social") ? "" : normalizeHost(handle);
          byHandle.set(handle, {
            seed_key: seedKey,
            author_name: displayName,
            primary_domain: memberDomain || publisherDomain,
            primary_category: "traditional_media",
            discovery_channel: "bluesky_starter_packs",
            profile_url: `https://bsky.app/profile/${encodeURIComponent(handle)}`,
            handle,
            original_rank: rank,
            observed_at: nowIso,
            evidence: [{
              kind: "author_profile",
              url: `https://bsky.app/profile/${encodeURIComponent(handle)}`,
              title: displayName,
              source_name: `${packName} Bluesky Starter Pack`,
              original_rank: rank,
              observed_at: nowIso,
            }],
            input_priority: 10_500 + rank,
          });
        }
        cursor = typeof payload.cursor === "string" ? payload.cursor : "";
        if (!cursor) break;
      } catch (err) {
        errors.push(`bluesky_list:${err instanceof Error ? err.message : "fetch_failed"}`);
        break;
      }
    }
  }
  candidates.push(...byHandle.values());
  if (selectedPacks.length === 0) errors.push("bluesky_no_verified_journalist_starter_packs");
  return { candidates, rejected, errors };
}

async function writeManifest(bucket: R2Bucket, manifest: ColdStartManifest): Promise<void> {
  const body = JSON.stringify(manifest);
  const httpMetadata = { contentType: "application/json; charset=utf-8" };
  await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/${manifest.run_id}.json`, body, { httpMetadata });
  await bucket.put(`${AUTHOR_COLD_START_MANIFEST_PREFIX}latest.json`, body, { httpMetadata });
}


function coldStartMissingFields(entry: {
  primary_category?: string;
  article_url?: string | null;
  profile_url?: string | null;
  homepage_url?: string | null;
  feed_url?: string | null;
  canonical_author_id?: string | null;
  identity_verification_state?: string | null;
}): string[] {
  const missing: string[] = [];
  if (!entry.article_url && !entry.feed_url && !entry.profile_url && !entry.homepage_url) missing.push("work_source");
  if (!entry.profile_url && !entry.homepage_url) missing.push("author_profile_or_homepage");
  if (!entry.feed_url) missing.push("subscription_feed_or_route");
  if (!entry.canonical_author_id) missing.push("canonical_author_id");
  if (!entry.identity_verification_state || entry.identity_verification_state !== "verified_existing") {
    missing.push("verified_identity");
  }
  return missing;
}


async function mapWithConcurrency<T, TResult>(
  items: readonly T[],
  concurrency: number,
  worker: (item: T, index: number) => Promise<TResult>
): Promise<TResult[]> {
  const results = new Array<TResult>(items.length);
  let nextIndex = 0;
  async function run(): Promise<void> {
    while (nextIndex < items.length) {
      const index = nextIndex;
      nextIndex += 1;
      results[index] = await worker(items[index], index);
    }
  }
  await Promise.all(Array.from({ length: Math.max(1, Math.min(concurrency, items.length)) }, () => run()));
  return results;
}

function enrichmentJobQueuedOrInProgress(result: {
  enqueued: boolean;
  reason: string;
  dedupStatus?: "completed" | "failed" | "queued";
}): boolean {
  return result.enqueued || (result.reason === "dedup_cooldown" && result.dedupStatus !== "completed" && result.dedupStatus !== "failed");
}

const COLD_START_SOURCE_LEDGER_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000;
const COLD_START_SOURCE_LEDGER_MAX_CANDIDATES = 2500;

function coldStartSourceLedgerKey(sourceName: string): string {
  return `${AUTHOR_COLD_START_MANIFEST_PREFIX}source-ledger/${sourceName}.json`;
}


function coldStartStrongIdentityKey(candidate: ColdStartCandidate): string {
  const handle = (candidate.handle || "").trim().toLowerCase();
  if (!handle) return "";
  const category = candidate.primary_category || "unknown";
  if (category === "medium" || category === "substack" || category === "x_articles") {
    return `${category}:handle:${handle}`;
  }
  return "";
}

export function dedupeColdStartCandidatesByStrongIdentity(
  candidates: readonly ColdStartCandidate[]
): ColdStartCandidate[] {
  const byIdentity = new Map<string, ColdStartCandidate>();
  const output: ColdStartCandidate[] = [];
  const mergeEvidence = (
    first: ColdStartCandidate,
    second: ColdStartCandidate
  ): ColdStartCandidate["evidence"] => {
    const merged: ColdStartCandidate["evidence"] = [];
    const seen = new Set<string>();
    for (const item of [...(first.evidence || []), ...(second.evidence || [])]) {
      const key = `${item.kind}:${item.url}`;
      if (seen.has(key)) continue;
      seen.add(key);
      merged.push(item);
    }
    return merged;
  };
  const observedMs = (candidate: ColdStartCandidate): number => {
    const values = [
      candidate.observed_at,
      ...(candidate.evidence || []).map((item) => item.observed_at),
    ]
      .map((value) => Date.parse(value || ""))
      .filter((value) => Number.isFinite(value));
    return values.length > 0 ? Math.max(...values) : 0;
  };
  const nameQuality = (candidate: ColdStartCandidate): number => {
    if (looksLikeOrganizationOrPublicationName(candidate.author_name, candidate.primary_domain)) return 0;
    return looksLikeNaturalPersonName(candidate.author_name) ? 2 : 1;
  };
  const preferredAuthorName = (existing: ColdStartCandidate, incoming: ColdStartCandidate): string => {
    const existingQuality = nameQuality(existing);
    const incomingQuality = nameQuality(incoming);
    if (incomingQuality !== existingQuality) {
      return incomingQuality > existingQuality ? incoming.author_name : existing.author_name;
    }
    const existingObserved = observedMs(existing);
    const incomingObserved = observedMs(incoming);
    if (incomingObserved !== existingObserved) {
      return incomingObserved > existingObserved ? incoming.author_name : existing.author_name;
    }
    const existingPriority = existing.input_priority || 999999;
    const incomingPriority = incoming.input_priority || 999999;
    if (incomingPriority !== existingPriority) {
      return incomingPriority < existingPriority ? incoming.author_name : existing.author_name;
    }
    return existing.author_name;
  };
  for (const candidate of candidates) {
    const key = coldStartStrongIdentityKey(candidate);
    if (!key) {
      output.push(candidate);
      continue;
    }
    const existing = byIdentity.get(key);
    if (!existing) {
      byIdentity.set(key, candidate);
      output.push(candidate);
      continue;
    }
    const base = (candidate.input_priority || 999999) < (existing.input_priority || 999999) ? candidate : existing;
    const authorName = preferredAuthorName(existing, candidate);
    const authorEvidenceRow = authorName === candidate.author_name ? candidate : existing;
    const replacement = {
      ...base,
      author_name: authorName,
      article_url: authorEvidenceRow.article_url,
      evidence: mergeEvidence(existing, candidate),
      input_priority: Math.min(existing.input_priority || 999999, candidate.input_priority || 999999),
    };
    const index = output.indexOf(existing);
    if (index >= 0) output[index] = replacement;
    byIdentity.set(key, replacement);
  }
  return output;
}

function coldStartCandidateDedupeKey(candidate: ColdStartCandidate): string {
  return candidate.seed_key || `${candidate.primary_category}:${candidate.primary_domain}:${normalizeNameKey(candidate.author_name)}`;
}

export function mergeColdStartSourceCandidates(
  currentCandidates: readonly ColdStartCandidate[],
  ledgerCandidates: readonly ColdStartCandidate[],
  maxCandidates = COLD_START_SOURCE_LEDGER_MAX_CANDIDATES
): { candidates: ColdStartCandidate[]; ledger_reuse_count: number } {
  const currentKeys = new Set(currentCandidates.map(coldStartCandidateDedupeKey));
  const merged = [...currentCandidates];
  let reused = 0;
  for (const candidate of ledgerCandidates) {
    const key = coldStartCandidateDedupeKey(candidate);
    if (!key || currentKeys.has(key)) continue;
    currentKeys.add(key);
    merged.push(candidate);
    reused += 1;
    if (merged.length >= maxCandidates) break;
  }
  return { candidates: dedupeColdStartCandidatesByStrongIdentity(merged).slice(0, maxCandidates), ledger_reuse_count: reused };
}

async function readColdStartSourceLedger(
  env: AuthorRegistryEnv,
  sourceName: string,
  nowIso: string
): Promise<ColdStartCandidate[]> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket) return [];
  try {
    const object = await bucket.get(coldStartSourceLedgerKey(sourceName));
    if (!object) return [];
    const parsed = await object.json() as { generated_at?: string; candidates?: ColdStartCandidate[] };
    const generatedAtMs = Date.parse(parsed.generated_at || "");
    if (!Number.isFinite(generatedAtMs) || Date.parse(nowIso) - generatedAtMs > COLD_START_SOURCE_LEDGER_MAX_AGE_MS) return [];
    const nowMs = Date.parse(nowIso);
    return (Array.isArray(parsed.candidates) ? parsed.candidates : []).filter((candidate) => {
      if (!candidate || typeof candidate.seed_key !== "string" || typeof candidate.author_name !== "string") return false;
      const observedMs = Date.parse(candidate.observed_at || "");
      return !Number.isFinite(observedMs) || nowMs - observedMs <= COLD_START_SOURCE_LEDGER_MAX_AGE_MS;
    });
  } catch {
    return [];
  }
}

async function writeColdStartSourceLedger(
  env: AuthorRegistryEnv,
  sourceName: string,
  candidates: readonly ColdStartCandidate[],
  nowIso: string
): Promise<void> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket) return;
  await bucket.put(coldStartSourceLedgerKey(sourceName), JSON.stringify({
    schema_version: 1,
    source: sourceName,
    generated_at: nowIso,
    candidates: candidates.slice(0, COLD_START_SOURCE_LEDGER_MAX_CANDIDATES),
  }), { httpMetadata: { contentType: "application/json; charset=utf-8" } });
}

async function recallColdStartSourceWithLedger(
  env: AuthorRegistryEnv,
  sourceName: string,
  currentCandidates: readonly ColdStartCandidate[],
  nowIso: string
): Promise<{ candidates: ColdStartCandidate[]; ledger_reuse_count: number }> {
  const ledgerCandidates = await readColdStartSourceLedger(env, sourceName, nowIso);
  const merged = mergeColdStartSourceCandidates(currentCandidates, ledgerCandidates);
  await writeColdStartSourceLedger(env, sourceName, merged.candidates, nowIso);
  return merged;
}

export async function runColdStartAuthorSelection(
  env: AuthorRegistryEnv,
  options: ColdStartRunOptions & {
    quotas?: Partial<Record<ColdStartCategory, number>>;
    fetchImpl?: FetchLike;
    nowIso?: string;
    runId?: string;
    invocationDeadlineMs?: number;
  } = {}
): Promise<ColdStartManifest> {
  const nowIso = options.nowIso || new Date().toISOString();
  const requestCounts: Record<string, number> = {};
  const inputErrors: string[] = [];
  const inputCounts: Record<string, number> = {};
  const ledgerCandidateCounts: Record<string, number> = {};
  const rawCandidates: ColdStartCandidate[] = [];
  const rejectedInputs: ColdStartCandidateRejection[] = [];
  const sourceDurationMs: Record<string, number> = {};
  const deadline = options.invocationDeadlineMs ?? Date.now() + AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS;
  const harvestEnd = deadline - 180_000;
  const selectionEnd = deadline - 60_000;
  const timedHarvest = async <T>(name: string, promise: Promise<T>): Promise<T> => {
    const startedAt = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      // Only read-only source tasks may be abandoned. Registry and queue writes
      // below always settle before manifest publication.
      return await Promise.race([promise, new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error("harvest_deadline")), Math.max(0, harvestEnd - startedAt));
      })]);
    } finally {
      clearTimeout(timer);
      sourceDurationMs[name] = Date.now() - startedAt;
      if (Date.now() >= harvestEnd) inputErrors.push(name + ":harvest_deadline");
    }
  };
  const timedSource = async <T>(name: string, promise: Promise<T>) => {
    try {
      return await timedHarvest(name, promise);
    } catch (error) {
      if (Date.now() < harvestEnd && !(error instanceof Error && error.message === "harvest_deadline")) throw error;
      return { candidates: [], errors: ["harvest_deadline"], rejected: [] };
    }
  };

  const emptyHarvest = { candidates: [], rejected: [], errors: [] };
  const recallSource = (
    sourceName: string,
    candidates: readonly ColdStartCandidate[],
    includeChannel?: boolean
  ): Promise<{ candidates: ColdStartCandidate[]; ledger_reuse_count: number }> | { candidates: ColdStartCandidate[]; ledger_reuse_count: number } =>
    includeChannel === false
      ? { candidates: [...candidates], ledger_reuse_count: 0 }
      : recallColdStartSourceWithLedger(env, sourceName, candidates, nowIso);
  const [catalogResult, sourceDirectoryResult, traditional, flipboard, bluesky, xworkmind, substack, substackReads, hackerBlogPosts, blogroll, longreads, alDaily, kagi, medium] = await withAuthorBudget(harvestEnd, async () => {
    const fetchImpl = boundedAuthorFetch(options.fetchImpl || fetch);
    const catalogTask = backendConfigured(env)
      ? timedHarvest("existing_catalog", fetchCatalogColdStartCandidates(env, options.catalogLimit ?? 2000, requestCounts))
          .then((value) => ({ value, error: null as unknown }))
          .catch((error: unknown) => ({ value: null, error }))
      : Promise.resolve({ value: null, error: new Error("missing_django_backend") });
    const sourceDirectoryTask = backendConfigured(env)
      ? timedHarvest("curated_source_directory", (async () => {
          requestCounts.django_source_directory = (requestCounts.django_source_directory || 0) + 1;
          return fetchDiscoverCatalogSourceDirectory(env);
        })())
          .then((value) => ({ value, error: null as unknown }))
          .catch((error: unknown) => ({ value: null, error }))
      : Promise.resolve({ value: null, error: new Error("missing_django_backend") });
    const traditionalTask = options.includeTraditionalSitemaps !== false
      ? timedSource("traditional_media_sitemaps", fetchTraditionalMediaSitemapCandidates({
          maxProfilesPerSource: options.traditionalMaxProfilesPerSource,
          minIntervalMs: options.traditionalMinIntervalMs,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const flipboardTask = options.includeFlipboard !== false
      ? timedSource("flipboard", fetchFlipboardCandidates({
          maxArticles: options.flipboardMaxArticles,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const blueskyTask = options.includeBlueskyStarterPacks !== false
      ? timedSource("bluesky_starter_packs", fetchBlueskyStarterPackCandidates({
          maxEntries: options.blueskyMaxEntries,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const xworkmindTask = options.includeXWorkMind !== false
      ? timedSource("xworkmind", fetchXWorkMindArticleCandidates({
          maxEntriesPerSort: options.xworkmindMaxEntriesPerSort,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const substackTask = options.includeSubstack !== false
      ? timedSource("substack_leaderboard", fetchSubstackLeaderboardCandidates({
          maxCategories: options.substackMaxCategories,
          maxPagesPerCategory: options.substackMaxPagesPerCategory,
          minIntervalMs: options.substackMinIntervalMs,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const substackReadsTask = options.includeSubstackReads !== false
      ? timedSource("substack_reads", fetchSubstackReadsCandidates({
          maxEntries: options.substackReadsMaxEntries,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const hackerBlogPostsTask = options.includeHackerBlogPosts !== false
      ? timedSource("hacker_blog_posts", fetchHackerBlogPostsCandidates({
          maxEntries: options.hackerBlogPostsMaxEntries,
          minIntervalMs: options.hackerBlogPostsMinIntervalMs,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const blogrollTask = options.includeBlogroll !== false
      ? timedSource("blogroll", fetchBlogrollCandidates({
          maxEntries: options.blogrollMaxEntries,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const longreadsTask = options.includeLongreads !== false
      ? timedSource("longreads", fetchLongreadsCandidates({
          maxArticles: options.longreadsMaxArticles,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const alDailyTask = options.includeAlDaily !== false
      ? timedSource("al_daily", fetchAlDailyCandidates({
          maxArticles: options.alDailyMaxArticles,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const kagiTask = options.includeKagiSmallWeb !== false
      ? timedSource("kagi_small_web", fetchKagiSmallWebCandidates({
          maxEntries: options.kagiMaxEntries,
          maxAuthors: options.kagiMaxAuthors,
          fetchImpl,
          requestCounts,
          nowIso,
        }))
      : Promise.resolve(emptyHarvest);
    const mediumTask = options.includeMedium !== false
      ? (async () => {
          // Medium topic HTML and tag RSS are the same rate-limited origin, so harvest them
          // sequentially inside one logical source task rather than racing two origin throttlers.
          const editorial = options.includeMediumEditorial !== false
            ? await timedSource("medium_editorial_curation", fetchMediumEditorialCandidates({
                maxTags: options.mediumEditorialMaxTags,
                minIntervalMs: options.mediumMinIntervalMs,
                fetchImpl,
                requestCounts,
                nowIso,
              }))
            : emptyHarvest;
          const tagRss = await timedSource("medium_tag_rss", fetchMediumTagCandidates({
            maxTags: options.mediumMaxTags,
            minIntervalMs: options.mediumMinIntervalMs,
            maxDurationMs: options.mediumMaxDurationMs,
            fetchImpl,
            requestCounts,
            nowIso,
          }));
          return { editorial, tagRss };
        })()
      : Promise.resolve({ editorial: emptyHarvest, tagRss: emptyHarvest });

    return Promise.all([
      catalogTask,
      sourceDirectoryTask,
      traditionalTask,
      flipboardTask,
      blueskyTask,
      xworkmindTask,
      substackTask,
      substackReadsTask,
      hackerBlogPostsTask,
      blogrollTask,
      longreadsTask,
      alDailyTask,
      kagiTask,
      mediumTask,
    ]);
  });
  for (const name of ["existing_catalog", "curated_source_directory", "traditional_media_sitemaps", "flipboard", "bluesky_starter_packs", "xworkmind", "substack_leaderboard", "substack_reads", "hacker_blog_posts", "blogroll", "longreads", "al_daily", "kagi_small_web", "medium_editorial_curation", "medium_tag_rss"]) {
    sourceDurationMs[name] = sourceDurationMs[name] || 0;
  }

  if (sourceDirectoryResult.value) {
    const directoryCandidates = sourceDirectoryResult.value
      .map((entry, index) => sourceDirectoryEntryToColdStartCandidate(entry, 8_000 + index))
      .filter((candidate): candidate is ColdStartCandidate => Boolean(candidate));
    inputCounts.curated_source_directory = directoryCandidates.length;
    rawCandidates.push(...directoryCandidates);
  } else {
    inputCounts.curated_source_directory = 0;
    inputErrors.push(`source_directory:${sourceDirectoryResult.error instanceof Error ? sourceDirectoryResult.error.message : "fetch_failed"}`);
  }

  if (catalogResult.value) {
    const catalogCandidates = (catalogResult.value.candidates || []).flatMap((candidate, index) =>
      // Existing catalog bylines are useful fallback recall, but they are not the approved
      // editorial/curation discovery channels from the cold-start source matrix. Keep them
      // behind Bluesky/Flipboard/official sitemap/Substack/blog curation evidence so a large
      // dirty catalog cannot crowd out auditable first-party channels.
      catalogCandidateToColdStartVariants(candidate, 45_000 + index)
    );
    inputCounts.existing_catalog = catalogCandidates.length;
    rawCandidates.push(...catalogCandidates);
  } else {
    inputCounts.existing_catalog = 0;
    inputErrors.push(`catalog:${catalogResult.error instanceof Error ? catalogResult.error.message : "fetch_failed"}`);
  }

  const traditionalRecall = await recallSource("traditional_media_sitemaps", traditional.candidates, options.includeTraditionalSitemaps);
  inputCounts.traditional_media_sitemaps = traditionalRecall.candidates.length;
  ledgerCandidateCounts["traditional_media_sitemaps"] = traditionalRecall.ledger_reuse_count;
  rawCandidates.push(...traditionalRecall.candidates);
  rejectedInputs.push(...traditional.rejected);
  inputErrors.push(...traditional.errors.map((error) => `traditional:${error}`));

  const flipboardRecall = await recallSource("flipboard", flipboard.candidates, options.includeFlipboard);
  inputCounts.flipboard = flipboardRecall.candidates.length;
  ledgerCandidateCounts["flipboard"] = flipboardRecall.ledger_reuse_count;
  rawCandidates.push(...flipboardRecall.candidates);
  rejectedInputs.push(...flipboard.rejected);
  inputErrors.push(...flipboard.errors.map((error) => `flipboard:${error}`));

  const blueskyRecall = await recallSource("bluesky_starter_packs", bluesky.candidates, options.includeBlueskyStarterPacks);
  inputCounts.bluesky_starter_packs = blueskyRecall.candidates.length;
  ledgerCandidateCounts["bluesky_starter_packs"] = blueskyRecall.ledger_reuse_count;
  rawCandidates.push(...blueskyRecall.candidates);
  rejectedInputs.push(...bluesky.rejected);
  inputErrors.push(...bluesky.errors.map((error) => `bluesky:${error}`));

  const xworkmindRecall = await recallSource("xworkmind", xworkmind.candidates, options.includeXWorkMind);
  inputCounts.xworkmind = xworkmindRecall.candidates.length;
  ledgerCandidateCounts["xworkmind"] = xworkmindRecall.ledger_reuse_count;
  rawCandidates.push(...xworkmindRecall.candidates);
  rejectedInputs.push(...xworkmind.rejected);
  inputErrors.push(...xworkmind.errors.map((error) => `xworkmind:${error}`));

  const substackRecall = await recallSource("substack_leaderboard", substack.candidates, options.includeSubstack);
  inputCounts.substack_leaderboard = substackRecall.candidates.length;
  ledgerCandidateCounts["substack_leaderboard"] = substackRecall.ledger_reuse_count;
  rawCandidates.push(...substackRecall.candidates);
  rejectedInputs.push(...substack.rejected);
  inputErrors.push(...substack.errors.map((error) => `substack:${error}`));

  const substackReadsRecall = await recallSource("substack_reads", substackReads.candidates, options.includeSubstackReads);
  inputCounts.substack_reads = substackReadsRecall.candidates.length;
  ledgerCandidateCounts["substack_reads"] = substackReadsRecall.ledger_reuse_count;
  rawCandidates.push(...substackReadsRecall.candidates);
  rejectedInputs.push(...substackReads.rejected);
  inputErrors.push(...substackReads.errors.map((error) => `substack_reads:${error}`));

  const hackerBlogPostsRecall = await recallSource("hacker_blog_posts", hackerBlogPosts.candidates, options.includeHackerBlogPosts);
  inputCounts.hacker_blog_posts = hackerBlogPostsRecall.candidates.length;
  ledgerCandidateCounts["hacker_blog_posts"] = hackerBlogPostsRecall.ledger_reuse_count;
  rawCandidates.push(...hackerBlogPostsRecall.candidates);
  rejectedInputs.push(...hackerBlogPosts.rejected);
  inputErrors.push(...hackerBlogPosts.errors.map((error) => `hacker_blog_posts:${error}`));

  const blogrollRecall = await recallSource("blogroll", blogroll.candidates, options.includeBlogroll);
  inputCounts.blogroll = blogrollRecall.candidates.length;
  ledgerCandidateCounts["blogroll"] = blogrollRecall.ledger_reuse_count;
  rawCandidates.push(...blogrollRecall.candidates);
  rejectedInputs.push(...blogroll.rejected);
  inputErrors.push(...blogroll.errors.map((error) => `blogroll:${error}`));

  const longreadsRecall = await recallSource("longreads", longreads.candidates, options.includeLongreads);
  inputCounts.longreads = longreadsRecall.candidates.length;
  ledgerCandidateCounts["longreads"] = longreadsRecall.ledger_reuse_count;
  rawCandidates.push(...longreadsRecall.candidates);
  rejectedInputs.push(...longreads.rejected);
  inputErrors.push(...longreads.errors.map((error) => `longreads:${error}`));

  const alDailyRecall = await recallSource("al_daily", alDaily.candidates, options.includeAlDaily);
  inputCounts.al_daily = alDailyRecall.candidates.length;
  ledgerCandidateCounts["al_daily"] = alDailyRecall.ledger_reuse_count;
  rawCandidates.push(...alDailyRecall.candidates);
  rejectedInputs.push(...alDaily.rejected);
  inputErrors.push(...alDaily.errors.map((error) => `al_daily:${error}`));

  const kagiRecall = await recallSource("kagi_small_web", kagi.candidates, options.includeKagiSmallWeb);
  inputCounts.kagi_small_web = kagiRecall.candidates.length;
  ledgerCandidateCounts["kagi_small_web"] = kagiRecall.ledger_reuse_count;
  rawCandidates.push(...kagiRecall.candidates);
  rejectedInputs.push(...kagi.rejected);
  inputErrors.push(...kagi.errors.map((error) => `kagi:${error}`));

  const mediumEditorialRecall = await recallSource(
    "medium_editorial_curation",
    medium.editorial.candidates,
    options.includeMedium !== false && options.includeMediumEditorial !== false
  );
  inputCounts.medium_editorial_curation = mediumEditorialRecall.candidates.length;
  ledgerCandidateCounts["medium_editorial_curation"] = mediumEditorialRecall.ledger_reuse_count;
  rawCandidates.push(...mediumEditorialRecall.candidates);
  rejectedInputs.push(...medium.editorial.rejected);
  inputErrors.push(...medium.editorial.errors.map((error) => `medium_editorial:${error}`));

  const mediumRecall = await recallSource("medium_tag_rss", medium.tagRss.candidates, options.includeMedium);
  inputCounts.medium_tag_rss = mediumRecall.candidates.length;
  ledgerCandidateCounts["medium_tag_rss"] = mediumRecall.ledger_reuse_count;
  rawCandidates.push(...mediumRecall.candidates);
  rejectedInputs.push(...medium.tagRss.rejected);
  inputErrors.push(...medium.tagRss.errors.map((error) => `medium:${error}`));

  const maxSelections = Math.max(1, Math.min(AUTHOR_COLD_START_TARGET, options.maxSelections ?? AUTHOR_COLD_START_TARGET));
  const classifiedCandidates = reclassifyColdStartCandidateCategories(rawCandidates, catalogResult.value?.candidates || [], catalogResult.value?.source_category_by_domain || {});
  const selection = selectColdStartCandidates(dedupeColdStartCandidatesByStrongIdentity(classifiedCandidates), { ...AUTHOR_COLD_START_QUOTAS, ...(options.quotas || {}) }, maxSelections);
  const entries: ColdStartManifestEntry[] = [];
  const dedupedAuthorIds = new Set<string>();
  let queuedCount = 0;
  let admittedExisting = 0;
  let alreadyIncomplete = 0;
  let queueFailed = 0;

  const candidatePool = selection.selected
    .concat(selection.remaining)
    .sort((a, b) => a.input_priority - b.input_priority || a.seed_key.localeCompare(b.seed_key));
  const registryLookups = new Map<string, Awaited<ReturnType<typeof lookupAuthorRegistry>>>();
  await mapWithConcurrency(candidatePool, 8, async (candidate) => {
    if (Date.now() >= selectionEnd - 60_000) return;
    const lookup = await lookupAuthorRegistry(env, {
      domain: candidate.primary_domain,
      authorName: candidate.author_name,
      handle: candidate.handle,
      sameAs: [candidate.profile_url, candidate.homepage_url].filter((url): url is string => Boolean(url)),
    });
    registryLookups.set(candidate.seed_key, lookup);
  });
  const candidateSeedFeedUrls = (candidate: ColdStartCandidate): string[] => Array.from(new Set(
    candidate.evidence
      .filter((item) => item.kind === "author_feed")
      .map((item) => String(item.url || "").trim())
      .filter((url) => Boolean(url) && url !== candidate.feed_url)
  )).slice(0, 5);
  const normalizedColdStartArticleKey = (url: string | null | undefined): string => {
    if (!url) return "";
    try {
      const parsed = new URL(url);
      parsed.hash = "";
      parsed.hostname = parsed.hostname.toLowerCase().replace(/^www\./, "");
      const xArticleMatch = /^\/[A-Za-z0-9_]{1,15}\/(?:status|article)\/(\d{10,25})/i.exec(parsed.pathname);
      if ((parsed.hostname === "x.com" || parsed.hostname === "twitter.com") && xArticleMatch) {
        return `xarticle:${xArticleMatch[1]}`;
      }
      return parsed.toString().replace(/\/+$/, "").toLowerCase();
    } catch {
      return String(url || "").trim().replace(/\/+$/, "").toLowerCase();
    }
  };
  const candidateHasUnrepresentedSeedEvidence = (
    candidate: ColdStartCandidate,
    record: {
      feed_url?: string | null;
      source_feeds?: Array<{ sourceUrl?: string | null; feedUrl?: string | null; rsshubRoute?: string | null }> | null;
      articles?: Array<{ url?: string | null }>;
    }
  ): boolean => {
    const existingFeedKeys = new Set([
      normalizedColdStartArticleKey(record.feed_url),
      ...(record.source_feeds || []).flatMap((sourceFeed) => [
        normalizedColdStartArticleKey(sourceFeed?.sourceUrl),
        normalizedColdStartArticleKey(sourceFeed?.feedUrl),
        normalizedColdStartArticleKey(sourceFeed?.rsshubRoute),
      ]),
    ].filter(Boolean));
    const candidateFeedKeys = [candidate.feed_url, ...candidateSeedFeedUrls(candidate)]
      .map(normalizedColdStartArticleKey)
      .filter(Boolean);
    if (candidateFeedKeys.some((key) => !existingFeedKeys.has(key))) return true;

    const existingArticleKeys = new Set((record.articles || []).map((article) => normalizedColdStartArticleKey(article?.url)).filter(Boolean));
    return coldStartCandidateSeedArticleUrls(candidate)
      .map(normalizedColdStartArticleKey)
      .filter(Boolean)
      .some((key) => !existingArticleKeys.has(key));
  };
  const seenRegistryAuthorIds = new Set<string>();
  let effectiveSelections = 0;
  const categoryCounts: Record<string, number> = {};

  while (candidatePool.length > 0 && effectiveSelections < maxSelections) {
    if (Date.now() >= selectionEnd) {
      inputErrors.push("selection:deadline_remaining_candidates=" + candidatePool.length);
      break;
    }
    const preferredCategory = CATEGORY_ORDER.find(
      (category) =>
        (categoryCounts[category] || 0) < (selection.quota_targets[category] || 0) &&
        candidatePool.some((candidate) => candidate.primary_category === category)
    );
    const candidateIndex = preferredCategory
      ? candidatePool.findIndex((candidate) => candidate.primary_category === preferredCategory)
      : 0;
    const candidate = candidatePool.splice(Math.max(0, candidateIndex), 1)[0];
    const lookup = registryLookups.get(candidate.seed_key) || await lookupAuthorRegistry(env, {
      domain: candidate.primary_domain,
      authorName: candidate.author_name,
      handle: candidate.handle,
      sameAs: [candidate.profile_url, candidate.homepage_url].filter((url): url is string => Boolean(url)),
    });
    if (lookup.hit && lookup.record) {
      const record = lookup.record;
      if (seenRegistryAuthorIds.has(record.author_id)) {
        entries.push({
          ...candidate,
          state: "rejected",
          canonical_author_id: record.author_id,
          matched_by: lookup.matchedBy,
          rejection_reason: "duplicate_registered_author",
          identity_verification_state: "rejected",
        });
        continue;
      }
      seenRegistryAuthorIds.add(record.author_id);
      dedupedAuthorIds.add(record.author_id);
      const hasValidWorks = countEditorialBibliographyWorks(record.articles) > 0;
      const hasVerifiedWorkSource = Boolean(
        (Array.isArray(record.source_feeds) && record.source_feeds.length > 0) || record.feed_url
      );
      if (
        hasValidWorks &&
        hasVerifiedWorkSource &&
        record.enrichment_status !== "failed" &&
        !candidateHasUnrepresentedSeedEvidence(candidate, record)
      ) {
        effectiveSelections += 1;
        categoryCounts[candidate.primary_category] = (categoryCounts[candidate.primary_category] || 0) + 1;
        admittedExisting += 1;
        entries.push({
          ...candidate,
          state: "admitted_existing_registry",
          canonical_author_id: record.author_id,
          matched_by: lookup.matchedBy,
          identity_verification_state: "verified_existing",
        });
        continue;
      }

      const queued = await enqueueColdStartInitialAndRevalidate(env, {
        authorId: record.author_id,
        domain: candidate.primary_domain,
        authorName: candidate.author_name,
        articleUrl: candidate.article_url || null,
        handle: candidate.handle || null,
        profileUrl: candidate.profile_url || null,
        homepageUrl: candidate.homepage_url || null,
        feedUrl: candidate.feed_url || null,
        seedFeedUrls: candidateSeedFeedUrls(candidate),
        seedArticleUrls: coldStartCandidateSeedArticleUrls(candidate),
        trigger: "cold_start",
        forceRefresh: true,
      });
      const queuedOrInProgress = enrichmentJobQueuedOrInProgress(queued);
      if (queued.revalidationFailed) queueFailed += 1;
      if (queued.enqueued) queuedCount += 1;
      else if (!queuedOrInProgress) queueFailed += 1;
      if (queuedOrInProgress) {
        effectiveSelections += 1;
        categoryCounts[candidate.primary_category] = (categoryCounts[candidate.primary_category] || 0) + 1;
      } else alreadyIncomplete += 1;
      entries.push({
        ...candidate,
        state: queuedOrInProgress ? "queued" : "already_registered_incomplete",
        canonical_author_id: record.author_id,
        matched_by: lookup.matchedBy,
        queue_reason: queued.reason,
        pending_revalidation: queued.pendingRevalidation,
        idempotency_key: queued.idempotencyKey || null,
        identity_verification_state: queuedOrInProgress ? "queued_for_verification" : "incomplete_existing",
      });
      continue;
    }

    const authorId = await computeCompositeAuthorId(candidate.primary_domain, candidate.author_name, false, candidate.handle);
    const queued = await enqueueColdStartInitialAndRevalidate(env, {
      authorId,
      domain: candidate.primary_domain,
      authorName: candidate.author_name,
      articleUrl: candidate.article_url || null,
      handle: candidate.handle || null,
      profileUrl: candidate.profile_url || null,
      homepageUrl: candidate.homepage_url || null,
      feedUrl: candidate.feed_url || null,
      seedFeedUrls: candidateSeedFeedUrls(candidate),
      seedArticleUrls: coldStartCandidateSeedArticleUrls(candidate),
      trigger: "cold_start",
      forceRefresh: false,
    });
    const queuedOrInProgress = enrichmentJobQueuedOrInProgress(queued);
    if (queued.revalidationFailed) queueFailed += 1;
    if (queued.enqueued) queuedCount += 1;
    else if (!queuedOrInProgress) queueFailed += 1;
    if (queuedOrInProgress) {
      effectiveSelections += 1;
      categoryCounts[candidate.primary_category] = (categoryCounts[candidate.primary_category] || 0) + 1;
    }
    entries.push({
      ...candidate,
      state: queuedOrInProgress ? "queued" : "queue_failed",
      canonical_author_id: authorId,
      queue_reason: queued.reason,
      pending_revalidation: queued.pendingRevalidation,
      idempotency_key: queued.idempotencyKey || null,
      identity_verification_state: queuedOrInProgress ? "queued_for_verification" : "queue_failed",
    });
  }

  for (const rejected of selection.rejected.concat(rejectedInputs)) {
    entries.push({
      seed_key: rejected.seed_key,
      author_name: rejected.author_name,
      primary_domain: rejected.primary_domain,
      primary_category: "uncategorized",
      discovery_channel: rejected.discovery_channel,
      evidence: [],
      input_priority: 999999,
      state: "rejected",
      rejection_reason: rejected.reason,
      identity_verification_state: "rejected",
    });
  }

  for (const entry of entries) {
    entry.missing_fields = coldStartMissingFields(entry);
  }
  const verificationPendingCount = entries.filter((entry) => entry.state === "queued").length;
  const deduplicatedSeedAuthorIds = new Set(
    entries
      .filter((entry) => entry.state !== "rejected" && entry.canonical_author_id)
      .map((entry) => entry.canonical_author_id)
  );
  const crossPlatformCandidateCount = entries.filter(
    (entry) => entry.state !== "rejected" && isCrossPlatformColdStartCandidate(entry)
  ).length;
  const quotaGaps = Object.fromEntries(
    CATEGORY_ORDER.map((category) => [
      category,
      Math.max(0, (selection.quota_targets[category] || 0) - (categoryCounts[category] || 0)),
    ])
  );
  const supplyQuotaGaps = Object.fromEntries(
    CATEGORY_ORDER.map((category) => [
      category,
      Math.max(0, (selection.quota_targets[category] || 0) - (selection.initial_quota_counts[category] || 0)),
    ])
  );
  const runHash = await sha256Hex(`${nowIso}:${selection.selected.map((candidate) => candidate.seed_key).join(",")}`);
  const manifest: ColdStartManifest = {
    schema_version: 1,
    run_id: options.runId || `${nowIso.slice(0, 10)}-${runHash.slice(0, 12)}`,
    generated_at: nowIso,
    target_total: AUTHOR_COLD_START_TARGET,
    quota_targets: { ...selection.quota_targets },
    max_selections: maxSelections,
    candidate_count: rawCandidates.length,
    selected_count: effectiveSelections,
    queued_count: queuedCount,
    admitted_existing_count: admittedExisting,
    already_registered_incomplete_count: alreadyIncomplete,
    queue_failed_count: queueFailed,
    rejected_count: selection.rejected.length + rejectedInputs.length,
    deduplicated_registered_author_count: dedupedAuthorIds.size,
    deduplicated_seed_author_count: deduplicatedSeedAuthorIds.size,
    deduplicated_candidate_count: selection.rejected.concat(rejectedInputs).filter((entry) =>
      entry.reason === "duplicate_seed_identity" || entry.reason === "duplicate_cross_platform_identity"
    ).length,
    verification_pending_count: verificationPendingCount,
    cross_platform_candidate_count: crossPlatformCandidateCount,
    category_counts: categoryCounts,
    quota_counts: categoryCounts,
    initial_quota_counts: selection.initial_quota_counts,
    eligible_supply_counts: selection.eligible_supply_counts,
    quota_gaps: quotaGaps,
    supply_quota_gaps: supplyQuotaGaps,
    redistributed_count: selection.redistributed_count,
    input_counts: inputCounts,
    ledger_candidate_counts: ledgerCandidateCounts,
    input_errors: inputErrors,
    channel_coverage: buildColdStartChannelCoverage(inputCounts, inputErrors),
    api_request_counts: requestCounts,
    source_duration_ms: sourceDurationMs,
    estimated_paid_cost_usd: 0,
    entries,
    rejected_candidates: selection.rejected.concat(rejectedInputs),
  };
  if (env.CONTENT_BUCKET) await writeManifest(env.CONTENT_BUCKET, manifest);
  return manifest;
}

function coldStartRunOptionsFromRequest(body: Record<string, unknown>, url: URL): ColdStartRunOptions {
  const numeric = (value: unknown): number | undefined => {
    const parsed = Number.parseInt(String(value ?? ""), 10);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : undefined;
  };
  const flag = (bodyValue: unknown, queryName: string): boolean | undefined => {
    if (typeof bodyValue === "boolean") return bodyValue;
    const queryValue = url.searchParams.get(queryName);
    if (queryValue === "true") return true;
    if (queryValue === "false") return false;
    return undefined;
  };
  const quotas = body.quotas && typeof body.quotas === "object" && !Array.isArray(body.quotas)
    ? Object.fromEntries(
        Object.entries(body.quotas as Record<string, unknown>)
          .map(([key, value]) => [key, Number.parseInt(String(value ?? ""), 10)] as const)
          .filter(([, value]) => Number.isFinite(value) && value >= 0)
      )
    : undefined;
  return {
    maxSelections: numeric(body.max_selections ?? url.searchParams.get("max_selections")),
    catalogLimit: numeric(body.catalog_limit ?? url.searchParams.get("catalog_limit")),
    substackMaxCategories: numeric(body.substack_max_categories ?? url.searchParams.get("substack_max_categories")),
    substackMaxPagesPerCategory: numeric(body.substack_max_pages ?? url.searchParams.get("substack_max_pages")),
    substackMinIntervalMs: numeric(body.substack_min_interval_ms ?? url.searchParams.get("substack_min_interval_ms")),
    includeSubstack: flag(body.include_substack, "include_substack"),
    includeSubstackReads: flag(body.include_substack_reads, "include_substack_reads"),
    substackReadsMaxEntries: numeric(body.substack_reads_max_entries ?? url.searchParams.get("substack_reads_max_entries")),
    includeMedium: flag(body.include_medium, "include_medium"),
    includeMediumEditorial: flag(body.include_medium_editorial, "include_medium_editorial"),
    includeTraditionalSitemaps: flag(body.include_traditional_sitemaps, "include_traditional_sitemaps"),
    traditionalMaxProfilesPerSource: numeric(
      body.traditional_max_profiles_per_source ?? url.searchParams.get("traditional_max_profiles_per_source")
    ),
    traditionalMinIntervalMs: numeric(body.traditional_min_interval_ms ?? url.searchParams.get("traditional_min_interval_ms")),
    includeFlipboard: flag(body.include_flipboard, "include_flipboard"),
    flipboardMaxArticles: numeric(body.flipboard_max_articles ?? url.searchParams.get("flipboard_max_articles")),
    includeBlueskyStarterPacks: flag(body.include_bluesky_starter_packs, "include_bluesky_starter_packs"),
    blueskyMaxEntries: numeric(body.bluesky_max_entries ?? url.searchParams.get("bluesky_max_entries")),
    includeXWorkMind: flag(body.include_xworkmind, "include_xworkmind"),
    xworkmindMaxEntriesPerSort: numeric(body.xworkmind_max_entries_per_sort ?? url.searchParams.get("xworkmind_max_entries_per_sort")),
    includeHackerBlogPosts: flag(body.include_hacker_blog_posts, "include_hacker_blog_posts"),
    hackerBlogPostsMaxEntries: numeric(body.hacker_blog_posts_max_entries ?? url.searchParams.get("hacker_blog_posts_max_entries")),
    hackerBlogPostsMinIntervalMs: numeric(body.hacker_blog_posts_min_interval_ms ?? url.searchParams.get("hacker_blog_posts_min_interval_ms")),
    includeBlogroll: flag(body.include_blogroll, "include_blogroll"),
    blogrollMaxEntries: numeric(body.blogroll_max_entries ?? url.searchParams.get("blogroll_max_entries")),
    includeLongreads: flag(body.include_longreads, "include_longreads"),
    longreadsMaxArticles: numeric(body.longreads_max_articles ?? url.searchParams.get("longreads_max_articles")),
    includeAlDaily: flag(body.include_al_daily, "include_al_daily"),
    alDailyMaxArticles: numeric(body.al_daily_max_articles ?? url.searchParams.get("al_daily_max_articles")),
    includeKagiSmallWeb: flag(body.include_kagi_small_web, "include_kagi_small_web"),
    kagiMaxEntries: numeric(body.kagi_max_entries ?? url.searchParams.get("kagi_max_entries")),
    kagiMaxAuthors: numeric(body.kagi_max_authors ?? url.searchParams.get("kagi_max_authors")),
    mediumMaxTags: numeric(body.medium_max_tags ?? url.searchParams.get("medium_max_tags")),
    mediumEditorialMaxTags: numeric(body.medium_editorial_max_tags ?? url.searchParams.get("medium_editorial_max_tags")),
    mediumMinIntervalMs: numeric(body.medium_min_interval_ms ?? url.searchParams.get("medium_min_interval_ms")),
    mediumMaxDurationMs: numeric(body.medium_max_duration_ms ?? url.searchParams.get("medium_max_duration_ms")),
    quotas,
  };
}

// A claimed run has one writer. Preserve the immutable manifest and record
// per-seed completion separately, so redelivery never restarts discovery or
// requeues a successful first wave. Queue sends remain at-least-once.
async function resumeRevalidations(
  env: AuthorRegistryEnv, manifest: ColdStartManifest, deadlineMs: number
): Promise<number> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket) throw new Error("missing_revalidation_bucket");
  let recovered = 0;
  let failed = false;
  for (const entry of manifest.entries) {
    if (!entry.pending_revalidation) continue;
    if (Date.now() >= deadlineMs - 60_000) throw new Error("revalidation_deadline");
    const key = `${AUTHOR_COLD_START_MANIFEST_PREFIX}revalidations/${manifest.run_id}/${await sha256Hex(entry.seed_key)}.json`;
    if (!(await bucket.get(key))) {
      const result = await sendRevalidation(env, entry.pending_revalidation);
      if (!result.enqueued) {
        failed = true;
        continue;
      }
      await bucket.put(key, JSON.stringify({ enqueued_at: new Date().toISOString() }));
    }
    recovered++;
  }
  if (failed) throw new Error("incomplete_revalidate_enqueue_failed");
  return recovered;
}

export async function processAuthorColdStartQueueMessage(
  message: Message<AuthorColdStartQueueMessage>,
  env: AuthorRegistryEnv,
  invocationDeadlineMs = Date.now() + AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS
): Promise<void> {
  const body = message.body;
  if (!body || body.kind !== "author_cold_start" || !body.runId) {
    message.ack();
    return;
  }
  if (Date.now() + 180_000 >= invocationDeadlineMs) {
    message.retry({ delaySeconds: 30 });
    return;
  }
  const bucket = env.CONTENT_BUCKET;
  const claim = await claimColdStartRun(bucket, body.runId, body.requestedAt || new Date().toISOString())
    .catch(() => "unavailable" as const);
  if (claim === "already_completed") {
    message.ack();
    return;
  }
  if (claim !== "claimed") {
    // A write may have committed before its response failed, or the original
    // invocation may have died. Recheck after expiry so a running receipt
    // cannot strand the only remaining delivery. A live winner will complete
    // before then, and the redelivery will simply acknowledge completion.
    message.retry({ delaySeconds: claim === "owned_by_other" ? Math.ceil(COLD_START_CLAIM_TTL_MS / 1000) : 60 });
    return;
  }
  const startedAt = new Date().toISOString();
  try {
    const previous = bucket ? await readColdStartManifest(bucket, body.runId) : null;
    const manifest = previous ?? await runColdStartAuthorSelection(env, {
      ...(body.options || {}),
      invocationDeadlineMs,
      runId: body.runId,
    });
    // Back off through the original queue message after local send retries.
    // The first redelivery resumes only the failed delayed jobs.
    if (!previous && manifest.entries.some((entry) => entry.pending_revalidation)) {
      throw new Error("incomplete_revalidate_enqueue_failed");
    }
    const recovered = await resumeRevalidations(env, manifest, invocationDeadlineMs);
    const completedAt = new Date().toISOString();
    await writeColdStartRunStatus(bucket, {
      schema_version: 1,
      run_id: body.runId,
      state: "completed",
      requested_at: body.requestedAt || startedAt,
      started_at: startedAt,
      completed_at: completedAt,
      selected_count: manifest.selected_count,
      queued_count: manifest.queued_count,
      revalidations_recovered: recovered,
      manifest_key: `${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/${manifest.run_id}.json`,
    });
    message.ack();
  } catch (err) {
    const failedAt = new Date().toISOString();
    await writeColdStartRunStatus(bucket, {
      schema_version: 1,
      run_id: body.runId,
      state: "failed",
      requested_at: body.requestedAt || startedAt,
      started_at: startedAt,
      failed_at: failedAt,
      error: err instanceof Error ? err.message : "cold_start_run_failed",
    });
    const attempts = typeof message.attempts === "number" ? message.attempts : 1;
    // Keep the delivery eligible for the configured retry limit and DLQ.
    message.retry({ delaySeconds: Math.min(300, 60 * attempts) });
  }
}

export async function handleAuthorColdStartQueue(
  messages: ReadonlyArray<Message<AuthorColdStartQueueMessage>>,
  env: AuthorRegistryEnv,
  invocationDeadlineMs = Date.now() + AUTHOR_ENRICH_BATCH_WALL_CLOCK_MS
): Promise<void> {
  for (const message of messages) {
    await processAuthorColdStartQueueMessage(message, env, invocationDeadlineMs);
  }
}

export interface ColdStartAdmissionRow {
  seed_key: string;
  author_name: string;
  primary_domain: string;
  primary_category: string;
  discovery_channel: string;
  original_rank: number | null;
  input_priority: number;
  canonical_author_id: string | null;
  registry_author_id: string | null;
  canonical_id_matches: boolean;
  duplicate_admitted_identity: boolean;
  admission_state: "admitted" | "incomplete" | "missing_registry_record" | "rejected_seed";
  identity_verification_state: string;
  enrichment_status: string | null;
  editorial_work_count: number;
  podcast_media_count: number;
  total_work_count: number;
  verified_sources: Array<{
    layer?: string | null;
    source_url: string | null;
    feed_url: string | null;
    rsshub_route: string | null;
  }>;
  source_feed_count: number;
  x_timeline_source_feed_count: number;
  unresolved_direct_article_url: string | null;
  missing_fields: string[];
  discovery_evidence: ColdStartEvidence[];
  /** Retryable continuation audit: non-empty means positive exhaustion was never proven. */
  next_archive_count: number;
  next_archive_urls: string[];
  /** Structured continuation states parsed from namespaced ledger tokens when present. */
  continuation_states: Array<{ adapter: string; domain: string; cursor: string | null; kind: string }>;
}

export interface ColdStartAdmissionReport {
  schema_version: 1;
  run_id: string;
  generated_at: string;
  manifest_generated_at: string;
  target_total: number;
  quota_targets: Record<string, number>;
  seed_selected_count: number;
  admitted_author_count: number;
  admitted_row_count: number;
  duplicate_admitted_identity_count: number;
  incomplete_count: number;
  missing_registry_record_count: number;
  rejected_seed_count: number;
  podcast_only_count: number;
  x_timeline_source_feed_violation_count: number;
  unresolved_direct_input_count: number;
  canonical_id_mismatch_count: number;
  cross_platform_admitted_count: number;
  admitted_category_counts: Record<string, number>;
  admitted_quota_gaps: Record<string, number>;
  rows: ColdStartAdmissionRow[];
  channel_coverage?: ColdStartChannelCoverage[];
}

function coldStartEvidenceUrlHost(rawUrl: string | null | undefined): string {
  if (!rawUrl) return "";
  try {
    return new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return "";
  }
}

function isXTimelineColdStartSourceFeed(sourceFeed: { feedUrl?: string | null; rsshubRoute?: string | null }): boolean {
  return (sourceFeed.rsshubRoute || "").startsWith("/twitter/user/") || (sourceFeed.feedUrl || "").includes("/twitter/user/");
}

async function readColdStartManifest(bucket: R2Bucket, runId?: string): Promise<ColdStartManifest | null> {
  const key = runId
    ? `${AUTHOR_COLD_START_MANIFEST_PREFIX}runs/${runId}.json`
    : `${AUTHOR_COLD_START_MANIFEST_PREFIX}latest.json`;
  const object = await bucket.get(key);
  if (!object) return null;
  const manifest = (await object.json()) as ColdStartManifest;
  return manifest && Array.isArray(manifest.entries) ? manifest : null;
}

/**
 * Derives the authoritative admission report from the immutable seed manifest plus the
 * current Author Registry. This intentionally avoids a second mutable admission truth:
 * queue completion order cannot corrupt the report, and retry/healing is reflected on read.
 */
export async function buildColdStartAdmissionReport(
  env: AuthorRegistryEnv,
  runId?: string
): Promise<ColdStartAdmissionReport | null> {
  const bucket = env.CONTENT_BUCKET;
  if (!bucket) return null;
  const manifest = await readColdStartManifest(bucket, runId);
  if (!manifest) return null;

  const rows = await mapWithConcurrency(manifest.entries, 12, async (entry): Promise<ColdStartAdmissionRow> => {
    const canonicalAuthorId = entry.canonical_author_id || null;
    const baseMissing = Array.isArray(entry.missing_fields) ? entry.missing_fields : [];
    if (entry.state === "rejected") {
      return {
        seed_key: entry.seed_key,
        author_name: entry.author_name,
        primary_domain: entry.primary_domain,
        primary_category: entry.primary_category,
        discovery_channel: entry.discovery_channel,
        original_rank: entry.original_rank ?? null,
        input_priority: entry.input_priority,
        canonical_author_id: canonicalAuthorId,
        registry_author_id: null,
        canonical_id_matches: false,
        duplicate_admitted_identity: false,
        admission_state: "rejected_seed",
        identity_verification_state: entry.identity_verification_state || "rejected",
        enrichment_status: null,
        editorial_work_count: 0,
        podcast_media_count: 0,
        total_work_count: 0,
        verified_sources: [],
        source_feed_count: 0,
        x_timeline_source_feed_count: 0,
        unresolved_direct_article_url: null,
        missing_fields: baseMissing,
        discovery_evidence: entry.evidence || [],
        next_archive_count: 0,
        next_archive_urls: [],
        continuation_states: [],
      };
    }

    const lookup = canonicalAuthorId
      ? await lookupAuthorRegistry(env, { authorId: canonicalAuthorId })
      : { hit: false, record: null };
    const record = lookup.hit ? lookup.record : null;
    const articles = Array.isArray(record?.articles) ? record.articles : [];
    const editorialWorkCount = countEditorialBibliographyWorks(articles);
    const podcastMediaCount = articles.filter((article) => article.content_kind === "podcast" || article.content_kind === "video").length;
    const sourceFeeds = Array.isArray(record?.source_feeds) ? record.source_feeds : [];
    const verifiedSources = sourceFeeds.map((sourceFeed) => ({
      layer: String(sourceFeed.layer || "") || null,
      source_url: sourceFeed.sourceUrl || null,
      feed_url: sourceFeed.feedUrl || null,
      rsshub_route: sourceFeed.rsshubRoute || null,
    }));
    if (record?.feed_url && !verifiedSources.some((source) => source.feed_url === record.feed_url)) {
      verifiedSources.push({ layer: String(record.enrichment_layer || "") || null, source_url: record.profile_url || null, feed_url: record.feed_url, rsshub_route: record.rsshub_route || null });
    }
    const recordDisplayName = (record?.display_name || "").trim();
    const recordNameMismatch = Boolean(
      record &&
        entry.author_name &&
        recordDisplayName &&
        namesConflict(entry.author_name, recordDisplayName)
    );
    const hasVerifiedWorkSource = verifiedSources.length > 0;
    const admissionState: ColdStartAdmissionRow["admission_state"] = !record
      ? "missing_registry_record"
      : record.identity_conflict || recordNameMismatch
        ? "incomplete"
        : editorialWorkCount > 0 && hasVerifiedWorkSource
          ? "admitted"
          : "incomplete";
    const currentMissingFields: string[] = [];
    if (editorialWorkCount === 0) currentMissingFields.push("editorial_work");
    if (!hasVerifiedWorkSource) currentMissingFields.push("verified_work_source");
    if (!record?.profile_url && !entry.profile_url && !entry.homepage_url && !(record?.same_as || []).length) {
      currentMissingFields.push("author_profile_or_homepage");
    }
    if (!verifiedSources.some((source) => source.feed_url || source.rsshub_route)) {
      currentMissingFields.push("subscription_feed_or_route");
    }
    if (!record?.author_id) currentMissingFields.push("canonical_author_id");
    if (editorialWorkCount === 0 && !hasVerifiedWorkSource) currentMissingFields.push("verified_identity");

    return {
      seed_key: entry.seed_key,
      author_name: entry.author_name,
      primary_domain: entry.primary_domain,
      primary_category: entry.primary_category,
      discovery_channel: entry.discovery_channel,
      original_rank: entry.original_rank ?? null,
      input_priority: entry.input_priority,
      canonical_author_id: canonicalAuthorId,
      registry_author_id: record?.author_id || null,
      canonical_id_matches: Boolean(record && canonicalAuthorId && record.author_id === canonicalAuthorId),
      duplicate_admitted_identity: false,
      admission_state: admissionState,
      identity_verification_state: record?.identity_conflict
        ? "identity_conflict"
        : recordNameMismatch
          ? "identity_name_mismatch"
          : editorialWorkCount > 0
            ? "verified_textual_works"
            : record
              ? "incomplete_no_textual_works"
              : "missing_registry_record",
      enrichment_status: record?.enrichment_status || null,
      editorial_work_count: editorialWorkCount,
      podcast_media_count: podcastMediaCount,
      total_work_count: articles.length,
      verified_sources: verifiedSources,
      source_feed_count: sourceFeeds.length,
      x_timeline_source_feed_count: sourceFeeds.filter(isXTimelineColdStartSourceFeed).length,
      unresolved_direct_article_url: record?.unresolved_direct_article_url || null,
      next_archive_count: Array.isArray(record?.next_archive_urls) ? record.next_archive_urls.length : 0,
      next_archive_urls: Array.isArray(record?.next_archive_urls) ? record.next_archive_urls : [],
      continuation_states: (Array.isArray(record?.next_archive_urls) ? record.next_archive_urls : [])
        .filter((url) => /^(?:deepwalk|x-articles):\/\//.test(url))
        .map((url) => {
          const m = /^(deepwalk|x-articles):\/\/([^/]+)\/([^?]+)(?:\?cursor=([^&]+))?/.exec(url);
          return {
            kind: m ? m[1] : "unknown",
            adapter: m ? m[2] : "unknown",
            domain: m ? m[3] : "unknown",
            cursor: m && m[4] ? decodeURIComponent(m[4]) : null,
          };
        }),
      missing_fields: currentMissingFields,
      discovery_evidence: entry.evidence || [],
    };
  });

  let duplicateAdmittedIdentityCount = 0;

  // Exact-name duplicate seeds are unresolved identity groups in the cold-start wave.
  // They may be cross-platform copies of one person or genuine namesakes; either way the
  // admission report must not silently count both as separate verified authors. Keep the
  // highest-priority row as the measurable candidate and mark the rest incomplete.
  const admittedRowsByName = new Map<string, ColdStartAdmissionRow[]>();
  for (const row of rows) {
    if (row.admission_state !== "admitted") continue;
    const key = normalizeNameKey(row.author_name);
    if (!key) continue;
    const group = admittedRowsByName.get(key) || [];
    group.push(row);
    admittedRowsByName.set(key, group);
  }
  for (const group of admittedRowsByName.values()) {
    if (group.length < 2) continue;
    group.sort((a, b) => a.input_priority - b.input_priority || a.seed_key.localeCompare(b.seed_key));
    for (const duplicate of group.slice(1)) {
      duplicate.admission_state = "incomplete";
      duplicate.identity_verification_state = "unresolved_exact_name_duplicate";
      duplicate.duplicate_admitted_identity = true;
      duplicateAdmittedIdentityCount += 1;
    }
  }

  const admittedCategoryCounts: Record<string, number> = {};
  const seenAdmittedAuthorIds = new Set<string>();
  let admittedRowCount = 0;
  let crossPlatformAdmittedCount = 0;
  for (const row of rows) {
    if (row.admission_state !== "admitted") continue;
    admittedRowCount += 1;
    const dedupeId = row.registry_author_id || row.canonical_author_id || row.seed_key;
    if (seenAdmittedAuthorIds.has(dedupeId)) {
      row.duplicate_admitted_identity = true;
      duplicateAdmittedIdentityCount += 1;
      continue;
    }
    seenAdmittedAuthorIds.add(dedupeId);
    admittedCategoryCounts[row.primary_category] = (admittedCategoryCounts[row.primary_category] || 0) + 1;
    const evidenceHosts = new Set<string>();
    for (const evidence of row.discovery_evidence) {
      const host = coldStartEvidenceUrlHost(evidence.canonical_url || evidence.url);
      if (host) evidenceHosts.add(host);
    }
    for (const source of row.verified_sources) {
      for (const url of [source.source_url, source.feed_url]) {
        const host = coldStartEvidenceUrlHost(url);
        if (host) evidenceHosts.add(host);
      }
    }
    if (evidenceHosts.size > 1) crossPlatformAdmittedCount += 1;
  }

  const admittedQuotaGaps = Object.fromEntries(
    CATEGORY_ORDER.map((category) => [
      category,
      Math.max(0, (manifest.quota_targets?.[category] || 0) - (admittedCategoryCounts[category] || 0)),
    ])
  );
  return {
    schema_version: 1,
    run_id: manifest.run_id,
    generated_at: new Date().toISOString(),
    manifest_generated_at: manifest.generated_at,
    target_total: manifest.target_total,
    quota_targets: manifest.quota_targets || {},
    seed_selected_count: manifest.selected_count,
    admitted_author_count: seenAdmittedAuthorIds.size,
    admitted_row_count: admittedRowCount,
    duplicate_admitted_identity_count: duplicateAdmittedIdentityCount,
    incomplete_count: rows.filter((row) => row.admission_state === "incomplete").length,
    missing_registry_record_count: rows.filter((row) => row.admission_state === "missing_registry_record").length,
    rejected_seed_count: rows.filter((row) => row.admission_state === "rejected_seed").length,
    podcast_only_count: rows.filter((row) => row.admission_state === "incomplete" && row.editorial_work_count === 0 && row.podcast_media_count > 0).length,
    x_timeline_source_feed_violation_count: rows.filter((row) => row.x_timeline_source_feed_count > 0).length,
    unresolved_direct_input_count: rows.filter((row) => Boolean(row.unresolved_direct_article_url)).length,
    canonical_id_mismatch_count: rows.filter((row) => row.registry_author_id && row.canonical_author_id && row.registry_author_id !== row.canonical_author_id).length,
    cross_platform_admitted_count: crossPlatformAdmittedCount,
    admitted_category_counts: admittedCategoryCounts,
    admitted_quota_gaps: admittedQuotaGaps,
    rows,
    channel_coverage: manifest.channel_coverage || [],
  };
}

export async function handleAuthorColdStartRun(
  request: Request,
  _ctx: ExecutionContext | undefined,
  env: AuthorRegistryEnv
): Promise<Response> {
  const url = new URL(request.url);
  if (request.method === "GET") {
    const runId = (url.searchParams.get("run_id") || "").trim();
    if (!env.CONTENT_BUCKET) {
      return Response.json({ code: "COLD_START_STORAGE_UNAVAILABLE", message: "R2 content bucket is not configured" }, { status: 503 });
    }
    if (url.searchParams.get("admission") === "1" || url.searchParams.get("admission") === "true") {
      const report = await buildColdStartAdmissionReport(env, runId || undefined);
      if (!report) {
        return Response.json({ code: "COLD_START_MANIFEST_NOT_FOUND", message: "No cold-start manifest has completed" }, { status: 404 });
      }
      return Response.json(report, { headers: { "Cache-Control": "no-store" } });
    }
    if (runId) {
      const statusObject = await env.CONTENT_BUCKET.get(coldStartRunStatusKey(runId));
      if (!statusObject) {
        return Response.json({ code: "COLD_START_RUN_NOT_FOUND", message: "Cold-start run not found" }, { status: 404 });
      }
      return Response.json(await statusObject.json(), { headers: { "Cache-Control": "no-store" } });
    }
    const latest = await env.CONTENT_BUCKET.get(`${AUTHOR_COLD_START_MANIFEST_PREFIX}latest.json`);
    if (!latest) {
      return Response.json({ code: "COLD_START_MANIFEST_NOT_FOUND", message: "No cold-start manifest has completed" }, { status: 404 });
    }
    return Response.json(await latest.json(), { headers: { "Cache-Control": "no-store" } });
  }

  let body: Record<string, unknown> = {};
  try {
    body = await request.json();
  } catch {
    body = {};
  }
  if (!env.CONTENT_BUCKET || !env.IMPORT_QUEUE) {
    return Response.json(
      { code: "COLD_START_QUEUE_UNAVAILABLE", message: "R2 content bucket and import queue are required" },
      { status: 503, headers: { "Cache-Control": "no-store" } }
    );
  }
  const requestedAt = new Date().toISOString();
  const randomPart = crypto.randomUUID().replace(/-/g, "").slice(0, 12);
  const runId = `${requestedAt.slice(0, 10)}-${randomPart}`;
  const options = coldStartRunOptionsFromRequest(body, url);
  await writeColdStartRunStatus(env.CONTENT_BUCKET, {
    schema_version: 1,
    run_id: runId,
    state: "queued",
    requested_at: requestedAt,
  });
  try {
    await env.IMPORT_QUEUE.send({
      kind: "author_cold_start",
      runId,
      requestedAt,
      options,
    } satisfies AuthorColdStartQueueMessage);
  } catch (err) {
    await writeColdStartRunStatus(env.CONTENT_BUCKET, {
      schema_version: 1,
      run_id: runId,
      state: "failed",
      requested_at: requestedAt,
      failed_at: new Date().toISOString(),
      error: err instanceof Error ? err.message : "queue_send_failed",
    });
    throw err;
  }
  return Response.json(
    {
      run_id: runId,
      state: "queued",
      requested_at: requestedAt,
      status_url: `/v1/authors/cold-start/run?run_id=${encodeURIComponent(runId)}`,
    },
    { status: 202, headers: { "Cache-Control": "no-store" } }
  );
}
