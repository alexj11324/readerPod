/**
 * Runtime hot-updatable Discover operating policy reader & validator (Issue #301 / ADR-0301).
 *
 * Scope:
 * - Publisher display tiers (`top_publishers`, `ordinary_publishers`)
 * - Recommendation concentration limits (`top_publisher_ceiling_pct`,
 *   `normal_publisher_ceiling_pct`, `independent_daily_cap`)
 * - Source operating overrides (`is_active` enable/pause, `feed_url_override`)
 *
 * Out of scope by design:
 * - Owner-approved paywall domain list (`discover-owner-paywall.ts`) stays completely
 *   separate and independent (`#341` paywall overlay separation).
 *
 * Propagation & Fail-Closed Semantics:
 * - PostgreSQL (via Django `/v1/discover/catalog/operating-policy` & `/catalog/source-directory`)
 *   is the sole runtime authority; R2 (`discover/policy/v1/operating-policy.json`) holds a
 *   digest-verified read-only projection written on PostgreSQL commit.
 * - Interactive Worker routes cache validated R2/backend snapshots in isolate memory for
 *   60 seconds (`OPERATING_POLICY_TTL_MS`). Scheduled collection/publication bypasses TTL cache.
 * - Compiled defaults (`revision: 0`) apply ONLY when no runtime override exists. Any
 *   present malformed, schema-invalid, or digest-mismatched policy fails closed.
 */

import { directoryFeedKey } from "./article-identity";
import { sha256HexSync } from "./markdown-content";
import type { DiscoverSourceDef } from "./discover";
import type { DiscoverCatalogSourceLifecycleState } from "./discover-catalog-sync";

export const OPERATING_POLICY_SCHEMA_VERSION = 1 as const;
export const DISCOVER_OPERATING_POLICY_R2_KEY = "discover/policy/v1/operating-policy.json";
export const OPERATING_POLICY_TTL_MS = 60_000;
export const OPERATING_POLICY_MAX_BYTES = 65_536;
export const OPERATING_POLICY_REVISION_HEADER = "X-ReaderPod-Operating-Policy-Revision";
export const OPERATING_POLICY_DIGEST_HEADER = "X-ReaderPod-Operating-Policy-Digest";
export const MAX_INDEPENDENT_DAILY_CAP = 20;

const MAX_TOP_PUBLISHERS = 100;
const MAX_ORDINARY_PUBLISHERS = 500;
const MAX_SOURCE_OVERRIDES = 250;

const DOMAIN_RE = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const HEX64_RE = /^[0-9a-f]{64}$/;

const CANONICAL_PUBLISHER_ALIASES: Readonly<Record<string, string>> = {
  "bbc.co.uk": "bbc.com",
  "news.bbc.co.uk": "bbc.com",
  "edition.cnn.com": "cnn.com",
  "amp.cnn.com": "cnn.com",
  "uk.reuters.com": "reuters.com",
  "ca.reuters.com": "reuters.com",
};

const FORBIDDEN_PAYWALL_KEYS = new Set([
  "paywall",
  "paywall_domains",
  "owner_paywall",
  "owner_paywall_domains",
  "discover_owner_paywall",
  "paywall_allowlist",
  "known_paywalled_domains",
  "domains",
]);

const ALLOWED_TOP_LEVEL_KEYS = new Set([
  "schema_version",
  "revision",
  "digest",
  "updated_at",
  "updated_by",
  "reason",
  "propagation_ttl_seconds",
  "publisher_tiers",
  "concentration_limits",
  "source_overrides",
]);

export interface DiscoverSourceOverride {
  readonly source_id: string | null;
  readonly target_feed_url: string;
  readonly is_active: boolean | null;
  readonly feed_url_override: string | null;
}

export interface DiscoverPublisherTiers {
  readonly top_publishers: readonly string[];
  readonly ordinary_publishers: readonly string[];
}

export interface DiscoverConcentrationLimits {
  readonly top_publisher_ceiling_pct: number;
  readonly normal_publisher_ceiling_pct: number;
  readonly independent_daily_cap: number;
}

export interface DiscoverOperatingPolicy {
  readonly schema_version: 1;
  readonly revision: number;
  readonly digest: string;
  readonly updated_at: string | null;
  readonly updated_by: string;
  readonly reason: string;
  readonly publisher_tiers: DiscoverPublisherTiers;
  readonly concentration_limits: DiscoverConcentrationLimits;
  readonly source_overrides: readonly DiscoverSourceOverride[];
}

const OPERATING_POLICY_LOCAL = Symbol("readerpodDiscoverOperatingPolicy");

export interface OperatingPolicyEnv {
  CONTENT_BUCKET?: R2Bucket;
  readonly [OPERATING_POLICY_LOCAL]?: DiscoverOperatingPolicy;
}

export function canonicalPolicyJson(value: unknown): string {
  if (value === null || typeof value !== "object") {
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return "[" + value.map(item => canonicalPolicyJson(item)).join(",") + "]";
  }
  const record = value as Record<string, unknown>;
  const entries = Object.entries(record)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return "{" + entries.map(([k, v]) => JSON.stringify(k) + ":" + canonicalPolicyJson(v)).join(",") + "}";
}

export function computeOperatingPolicyDigest(body: {
  schema_version: 1;
  publisher_tiers: DiscoverPublisherTiers;
  concentration_limits: DiscoverConcentrationLimits;
  source_overrides: readonly DiscoverSourceOverride[];
}): string {
  return sha256HexSync(canonicalPolicyJson(body));
}

function canonicalPublisherHost(host: string): string {
  const cleaned = host.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  if (Object.hasOwn(CANONICAL_PUBLISHER_ALIASES, cleaned)) {
    return CANONICAL_PUBLISHER_ALIASES[cleaned];
  }
  return cleaned.endsWith(".reuters.com") ? "reuters.com" : cleaned;
}

function assertObject(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("discover_operating_policy_unavailable");
  }
  return value as Record<string, unknown>;
}

function assertAllowedKeys(record: Record<string, unknown>, allowed: ReadonlySet<string>): void {
  for (const key of Object.keys(record)) {
    if (FORBIDDEN_PAYWALL_KEYS.has(key) || !allowed.has(key)) {
      throw new Error("discover_operating_policy_unavailable");
    }
  }
}

function validateBareDomainList(value: unknown, maxItems: number): readonly string[] {
  if (!Array.isArray(value) || value.length > maxItems) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const seen = new Set<string>();
  const out: string[] = [];
  for (const entry of value) {
    if (
      typeof entry !== "string" ||
      !entry ||
      entry.length > 253 ||
      entry !== entry.trim() ||
      entry !== entry.toLowerCase() ||
      entry.startsWith("www.") ||
      !DOMAIN_RE.test(entry)
    ) {
      throw new Error("discover_operating_policy_unavailable");
    }
    const canonical = canonicalPublisherHost(entry);
    if (canonical !== entry || seen.has(canonical)) {
      throw new Error("discover_operating_policy_unavailable");
    }
    seen.add(canonical);
    out.push(canonical);
  }
  return out.sort();
}

function validateStrictInt(value: unknown, low: number, high: number): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < low || value > high) {
    throw new Error("discover_operating_policy_unavailable");
  }
  return value;
}

function validatePublicHttpsUrl(value: unknown): string {
  if (
    typeof value !== "string" ||
    !value ||
    value !== value.trim() ||
    value.length > 2048 ||
    /[\s#\\]/.test(value)
  ) {
    throw new Error("discover_operating_policy_unavailable");
  }
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error("discover_operating_policy_unavailable");
  }
  if (
    parsed.protocol !== "https:" ||
    parsed.username ||
    parsed.password ||
    !DOMAIN_RE.test(parsed.hostname.toLowerCase().replace(/\.$/, "")) ||
    !directoryFeedKey(value)
  ) {
    throw new Error("discover_operating_policy_unavailable");
  }
  return value;
}

const DEFAULT_POLICY_BODY = {
  schema_version: OPERATING_POLICY_SCHEMA_VERSION,
  publisher_tiers: {
    top_publishers: ["reuters.com"],
    ordinary_publishers: [],
  },
  concentration_limits: {
    top_publisher_ceiling_pct: 10,
    normal_publisher_ceiling_pct: 5,
    independent_daily_cap: 2,
  },
  source_overrides: [] as readonly DiscoverSourceOverride[],
} as const;

export const DEFAULT_DISCOVER_OPERATING_POLICY: DiscoverOperatingPolicy = Object.freeze({
  ...DEFAULT_POLICY_BODY,
  revision: 0,
  digest: computeOperatingPolicyDigest(DEFAULT_POLICY_BODY),
  updated_at: null,
  updated_by: "compiled_default",
  reason: "Compiled default Discover operating policy",
});

export function parseDiscoverOperatingPolicy(raw: unknown): DiscoverOperatingPolicy {
  const obj = assertObject(raw);
  assertAllowedKeys(obj, ALLOWED_TOP_LEVEL_KEYS);

  if (obj.schema_version !== OPERATING_POLICY_SCHEMA_VERSION) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const revision = obj.revision;
  if (typeof revision !== "number" || !Number.isSafeInteger(revision) || revision < 0) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const digest = obj.digest;
  if (typeof digest !== "string" || !HEX64_RE.test(digest)) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const updatedAt = obj.updated_at;
  if (updatedAt !== null && (typeof updatedAt !== "string" || !updatedAt.trim())) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const updatedBy = obj.updated_by;
  const reason = obj.reason;
  if (typeof updatedBy !== "string" || !updatedBy.trim() || typeof reason !== "string" || !reason.trim()) {
    throw new Error("discover_operating_policy_unavailable");
  }
  if (
    obj.propagation_ttl_seconds !== undefined &&
    (typeof obj.propagation_ttl_seconds !== "number" ||
      !Number.isSafeInteger(obj.propagation_ttl_seconds) ||
      obj.propagation_ttl_seconds < 1)
  ) {
    throw new Error("discover_operating_policy_unavailable");
  }

  const rawTiers = assertObject(obj.publisher_tiers);
  assertAllowedKeys(rawTiers, new Set(["top_publishers", "ordinary_publishers"]));
  const topPublishers = validateBareDomainList(rawTiers.top_publishers, MAX_TOP_PUBLISHERS);
  const ordinaryPublishers = validateBareDomainList(rawTiers.ordinary_publishers, MAX_ORDINARY_PUBLISHERS);
  const topSet = new Set(topPublishers);
  if (ordinaryPublishers.some(domain => topSet.has(domain))) {
    throw new Error("discover_operating_policy_unavailable");
  }

  const rawLimits = assertObject(obj.concentration_limits);
  assertAllowedKeys(
    rawLimits,
    new Set(["top_publisher_ceiling_pct", "normal_publisher_ceiling_pct", "independent_daily_cap"])
  );
  const topCeiling = validateStrictInt(rawLimits.top_publisher_ceiling_pct, 1, 100);
  const normalCeiling = validateStrictInt(rawLimits.normal_publisher_ceiling_pct, 1, 100);
  if (normalCeiling > topCeiling) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const independentCap = validateStrictInt(rawLimits.independent_daily_cap, 1, MAX_INDEPENDENT_DAILY_CAP);

  if (!Array.isArray(obj.source_overrides) || obj.source_overrides.length > MAX_SOURCE_OVERRIDES) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const seenTargets = new Set<string>();
  const seenReplacements = new Set<string>();
  const overrides: DiscoverSourceOverride[] = [];
  for (const item of obj.source_overrides) {
    const entry = assertObject(item);
    assertAllowedKeys(entry, new Set(["source_id", "target_feed_url", "is_active", "feed_url_override"]));
    let sourceId: string | null = null;
    if (entry.source_id !== undefined && entry.source_id !== null) {
      if (typeof entry.source_id !== "string" || !UUID_RE.test(entry.source_id)) {
        throw new Error("discover_operating_policy_unavailable");
      }
      sourceId = entry.source_id.toLowerCase();
    }
    const targetFeedUrl = validatePublicHttpsUrl(entry.target_feed_url);
    const isActive = entry.is_active === undefined ? null : entry.is_active;
    if (isActive !== null && typeof isActive !== "boolean") {
      throw new Error("discover_operating_policy_unavailable");
    }
    const feedUrlOverride =
      entry.feed_url_override === undefined || entry.feed_url_override === null
        ? null
        : validatePublicHttpsUrl(entry.feed_url_override);
    if (isActive === null && feedUrlOverride === null) {
      throw new Error("discover_operating_policy_unavailable");
    }
    const targetKey = directoryFeedKey(targetFeedUrl);
    if (!targetKey || seenTargets.has(targetKey)) {
      throw new Error("discover_operating_policy_unavailable");
    }
    seenTargets.add(targetKey);
    if (feedUrlOverride !== null) {
      const overrideKey = directoryFeedKey(feedUrlOverride);
      if (!overrideKey || (overrideKey === targetKey && isActive === null) || seenReplacements.has(overrideKey)) {
        throw new Error("discover_operating_policy_unavailable");
      }
      seenReplacements.add(overrideKey);
    }
    overrides.push({
      source_id: sourceId,
      target_feed_url: targetFeedUrl,
      is_active: isActive,
      feed_url_override: feedUrlOverride,
    });
  }
  overrides.sort((a, b) => (a.target_feed_url < b.target_feed_url ? -1 : a.target_feed_url > b.target_feed_url ? 1 : 0));

  const body = {
    schema_version: OPERATING_POLICY_SCHEMA_VERSION,
    publisher_tiers: {
      top_publishers: topPublishers,
      ordinary_publishers: ordinaryPublishers,
    },
    concentration_limits: {
      top_publisher_ceiling_pct: topCeiling,
      normal_publisher_ceiling_pct: normalCeiling,
      independent_daily_cap: independentCap,
    },
    source_overrides: overrides,
  };
  if (canonicalPolicyJson(body).length > OPERATING_POLICY_MAX_BYTES) {
    throw new Error("discover_operating_policy_unavailable");
  }
  const computedDigest = computeOperatingPolicyDigest(body);
  if (computedDigest !== digest) {
    throw new Error("discover_operating_policy_unavailable");
  }
  return {
    ...body,
    revision,
    digest,
    updated_at: updatedAt,
    updated_by: updatedBy,
    reason,
  };
}

export function withDiscoverOperatingPolicy<T extends OperatingPolicyEnv>(
  env: T,
  policy: DiscoverOperatingPolicy
): T {
  return { ...env, [OPERATING_POLICY_LOCAL]: policy };
}

export function pinnedDiscoverOperatingPolicy(env?: OperatingPolicyEnv): DiscoverOperatingPolicy | undefined {
  return env?.[OPERATING_POLICY_LOCAL];
}

// Per-R2Bucket short-TTL isolate cache (avoids leaking state across test buckets).
const r2PolicyCache = new WeakMap<R2Bucket, { policy: DiscoverOperatingPolicy; fetchedAt: number }>();

export function invalidateDiscoverOperatingPolicyCache(bucket?: R2Bucket): void {
  if (bucket) {
    r2PolicyCache.delete(bucket);
  }
}

export function cacheDiscoverOperatingPolicy(
  bucket: R2Bucket | undefined,
  policy: DiscoverOperatingPolicy,
  nowMs = Date.now()
): void {
  if (bucket) {
    r2PolicyCache.set(bucket, { policy, fetchedAt: nowMs });
  }
}

/**
 * Load the runtime Discover operating policy once per operation.
 *
 * Resolution order:
 * 1. Operation-pinned policy attached via `withDiscoverOperatingPolicy`.
 * 2. Digest-verified R2 projection (`discover/policy/v1/operating-policy.json`), cached for
 *    up to `OPERATING_POLICY_TTL_MS` (60s) unless `options.fresh` is true.
 * 3. Compiled baseline (`DEFAULT_DISCOVER_OPERATING_POLICY`, revision 0) ONLY when no
 *    runtime policy object exists. Present malformed/corrupt/tampered objects fail closed.
 */
export async function loadDiscoverOperatingPolicy(
  env: OperatingPolicyEnv,
  options: { fresh?: boolean; nowMs?: number } = {}
): Promise<DiscoverOperatingPolicy> {
  const pinned = env[OPERATING_POLICY_LOCAL];
  if (pinned) return pinned;

  const bucket = env.CONTENT_BUCKET;
  if (!bucket) return DEFAULT_DISCOVER_OPERATING_POLICY;

  const nowMs = options.nowMs ?? Date.now();
  if (!options.fresh) {
    const cached = r2PolicyCache.get(bucket);
    if (cached && nowMs - cached.fetchedAt >= 0 && nowMs - cached.fetchedAt < OPERATING_POLICY_TTL_MS) {
      return cached.policy;
    }
  }

  let obj: R2ObjectBody | null;
  try {
    obj = await bucket.get(DISCOVER_OPERATING_POLICY_R2_KEY);
  } catch (error) {
    if (!options.fresh) {
      const staleCached = r2PolicyCache.get(bucket);
      console.warn(
        "discover_operating_policy_read_fallback",
        error instanceof Error ? error.message : String(error),
      );
      if (staleCached) return staleCached.policy;
      return DEFAULT_DISCOVER_OPERATING_POLICY;
    }
    r2PolicyCache.delete(bucket);
    throw error;
  }
  if (!obj) {
    // No runtime override has been published yet; use compiled baseline (revision 0).
    r2PolicyCache.set(bucket, { policy: DEFAULT_DISCOVER_OPERATING_POLICY, fetchedAt: nowMs });
    return DEFAULT_DISCOVER_OPERATING_POLICY;
  }

  let parsedRaw: unknown;
  try {
    const text = await obj.text();
    if (text.length > OPERATING_POLICY_MAX_BYTES * 2) {
      throw new Error("discover_operating_policy_unavailable");
    }
    parsedRaw = JSON.parse(text);
  } catch {
    r2PolicyCache.delete(bucket);
    throw new Error("discover_operating_policy_unavailable");
  }
  try {
    const validated = parseDiscoverOperatingPolicy(parsedRaw);
    r2PolicyCache.set(bucket, { policy: validated, fetchedAt: nowMs });
    return validated;
  } catch {
    r2PolicyCache.delete(bucket);
    throw new Error("discover_operating_policy_unavailable");
  }
}

/**
 * Apply runtime `source_overrides` (enable/pause and feed endpoint overrides) to the merged
 * source list and lifecycle map WITHOUT altering `#341` paywall overlay separation or
 * clearing `is_withdrawn` tombstones.
 */
export function applyOperatingPolicyToSources(
  sources: readonly DiscoverSourceDef[],
  lifecycleStates: ReadonlyMap<string, DiscoverCatalogSourceLifecycleState>,
  policy: DiscoverOperatingPolicy
): {
  sources: DiscoverSourceDef[];
  lifecycleStates: Map<string, DiscoverCatalogSourceLifecycleState>;
} {
  const nextLifecycle = new Map(lifecycleStates);
  if (!policy.source_overrides.length) {
    return { sources: [...sources], lifecycleStates: nextLifecycle };
  }

  const byTargetKey = new Map<string, DiscoverSourceOverride>();
  const byReplacementKey = new Map<string, DiscoverSourceOverride>();
  for (const override of policy.source_overrides) {
    const targetKey = directoryFeedKey(override.target_feed_url);
    if (targetKey) byTargetKey.set(targetKey, override);
    if (override.feed_url_override) {
      const replacementKey = directoryFeedKey(override.feed_url_override);
      if (replacementKey) byReplacementKey.set(replacementKey, override);
    }
  }

  const existingKeys = new Set<string>();
  for (const source of sources) {
    const key = directoryFeedKey(source.feedUrl);
    if (key) existingKeys.add(key);
  }

  const nextSources: DiscoverSourceDef[] = [];
  const emittedKeys = new Set<string>();

  for (const source of sources) {
    const originalKey = directoryFeedKey(source.feedUrl);
    const directOverride = originalKey ? byTargetKey.get(originalKey) : undefined;
    const replacementOverride = !directOverride && originalKey ? byReplacementKey.get(originalKey) : undefined;
    const override = directOverride ?? replacementOverride;

    if (!override) {
      if (originalKey) {
        if (emittedKeys.has(originalKey)) continue;
        emittedKeys.add(originalKey);
      }
      nextSources.push(source);
      continue;
    }

    const existingLifecycle = originalKey ? nextLifecycle.get(originalKey) : undefined;
    // Never clear an explicit withdrawal tombstone via operating policy override.
    if (existingLifecycle?.is_withdrawn === true) {
      if (originalKey) {
        if (emittedKeys.has(originalKey)) continue;
        emittedKeys.add(originalKey);
      }
      nextSources.push({ ...source, isActive: false });
      continue;
    }

    const effectiveFeedUrl =
      directOverride && directOverride.feed_url_override ? directOverride.feed_url_override : source.feedUrl;
    const effectiveKey = directoryFeedKey(effectiveFeedUrl);

    // If PostgreSQL already emitted the replacement row (in any order), drop the superseded embedded target row.
    if (
      directOverride &&
      directOverride.feed_url_override &&
      effectiveKey &&
      effectiveKey !== originalKey &&
      (existingKeys.has(effectiveKey) || emittedKeys.has(effectiveKey))
    ) {
      continue;
    }
    if (effectiveKey && emittedKeys.has(effectiveKey)) {
      continue;
    }

    let effectiveDomain = source.domain;
    if (directOverride && directOverride.feed_url_override) {
      try {
        const host = new URL(effectiveFeedUrl).hostname.toLowerCase().replace(/^www\./, "");
        if (host) effectiveDomain = host;
      } catch {
        // Keep prior domain if malformed (parser already rejects malformed URLs).
      }
    }

    // Never reactivate an embedded source that failed validation (`blockerNote` or static `isActive === false` without PG backing).
    const baseAllowed = !source.blockerNote && (source.isActive !== false || existingLifecycle !== undefined);
    const effectiveActive =
      override.is_active === null ? source.isActive !== false : override.is_active && baseAllowed;

    if (effectiveKey) {
      emittedKeys.add(effectiveKey);
      const existingReplacementLifecycle = nextLifecycle.get(effectiveKey);
      const isWithdrawn = existingReplacementLifecycle?.is_withdrawn === true;
      nextLifecycle.set(effectiveKey, {
        feed_url: effectiveFeedUrl,
        is_active: isWithdrawn ? false : effectiveActive,
        is_withdrawn: isWithdrawn,
      });
    }

    nextSources.push({
      ...source,
      domain: effectiveDomain,
      feedUrl: effectiveFeedUrl,
      isActive: effectiveActive,
    });
  }

  return { sources: nextSources, lifecycleStates: nextLifecycle };
}
