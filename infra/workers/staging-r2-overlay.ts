// Staging environment isolation & Zone A read-only public overlay.
//
// Industry-standard staging architecture for ReaderPod:
// - Zero duplicate Discover/RSS scraping Crons in staging.
// - Staging reads the live Zone A public Discover catalog, public reading cache,
//   public author registry, public publisher brand assets, and public voice previews
//   read-only from Production R2 (`PROD_PUBLIC_CONTENT_BUCKET`) when not overridden
//   in staging R2 (`CONTENT_BUCKET`).
// - ALL writes, deletes, and listings go strictly to Staging R2 (`CONTENT_BUCKET`),
//   never Production R2.
// - Per-user private/personalization data (including `discover/signals/*`, user sync,
//   imports, PDFs, TTS caches, translations) NEVER read through to Production R2.

const PUBLIC_ZONE_A_EXACT_KEYS = new Set<string>([
  "discover/catalog_v1.json",
  "discover/source-state/v1.json",
  "discover/rss-only/v1.json",
  "discover/policy/v1/operating-policy.json",
  "feeds/rsshub-routes-popular/v1.json",
]);

const PUBLIC_ZONE_A_PREFIXES: readonly string[] = [
  "discover/publication/v1/",
  "discover/catalog-witness/v1/",
  "cache/discover-public/v1/",
  "cache/extract/v6/",
  "cache/url-resolve/v1/",
  "cache/classify/v1/",
  "cache/voice-previews/v1/",
  "feeds/apple-podcasts-top/v1/",
  "feeds/directory-live/",
  "feeds/rsshub-cache/v1/",
  "authors/",
  "publishers/by-domain/",
  "publishers/assets/",
];

const PROD_AUTHORITATIVE_ZONE_A_EXACT_KEYS = new Set<string>([
  "discover/catalog_v1.json",
  "discover/policy/v1/operating-policy.json",
]);

const PROD_AUTHORITATIVE_ZONE_A_PREFIXES: readonly string[] = [
  "discover/publication/v1/",
  "discover/catalog-witness/v1/",
  "cache/discover-public/v1/",
  "feeds/directory-live/",
];

/**
 * Strict fail-closed allowlist of Zone A public R2 keys that staging may read
 * from `PROD_PUBLIC_CONTENT_BUCKET` as a read-only fallback.
 *
 * Explicitly excludes per-user keys (`discover/signals/*`, `users/*`, `private/*`,
 * `sync/*`, `imports/*`, `pdfs/*`) and rejects path traversal (`..`, leading `/`).
 */
export function isPublicZoneAReadThroughKey(rawKey: string): boolean {
  if (!rawKey || rawKey.startsWith("/") || rawKey.includes("\\") || rawKey.includes("\0")) {
    return false;
  }
  const segments = rawKey.split("/");
  if (segments.some((seg) => seg === "..")) {
    return false;
  }
  if (PUBLIC_ZONE_A_EXACT_KEYS.has(rawKey)) {
    return true;
  }
  return PUBLIC_ZONE_A_PREFIXES.some((prefix) => rawKey.startsWith(prefix));
}

/**
 * Strict subset of Zone A public keys where Production R2 (`PROD_PUBLIC_CONTENT_BUCKET`)
 * is authoritative in staging and MUST be checked BEFORE `stagingBucket`.
 *
 * Avoids 2x R2 round-trips on high-fanout Discover proof `head()` checks against an empty
 * staging bucket and prevents a cold staging bootstrap from shadowing Prod's snapshot.
 */
export function isProdAuthoritativeZoneAKey(rawKey: string): boolean {
  if (!isPublicZoneAReadThroughKey(rawKey)) {
    return false;
  }
  if (PROD_AUTHORITATIVE_ZONE_A_EXACT_KEYS.has(rawKey)) {
    return true;
  }
  return PROD_AUTHORITATIVE_ZONE_A_PREFIXES.some((prefix) => rawKey.startsWith(prefix));
}

function isPublicZoneAListPrefix(rawPrefix: string | undefined): boolean {
  if (!rawPrefix || rawPrefix.startsWith("/") || rawPrefix.includes("\\") || rawPrefix.includes("\0")) {
    return false;
  }
  if (rawPrefix.split("/").some((seg) => seg === "..")) {
    return false;
  }
  return PUBLIC_ZONE_A_PREFIXES.some((prefix) => rawPrefix.startsWith(prefix));
}

/**
 * Wraps Staging's writable `stagingBucket` with a strict read-only Zone A
 * overlay to `prodReadOnlyBucket`.
 *
 * Guarantees:
 * - `put` / `delete` / `list` NEVER touch `prodReadOnlyBucket`.
 * - For Prod-authoritative Zone A prefixes (`discover/publication/v1/`,
 *   `cache/discover-public/v1/`, `feeds/directory-live/`), `get` / `head` read
 *   `prodReadOnlyBucket` FIRST and fall back to `stagingBucket` only if absent in Prod.
 * - Other allowlisted Zone A public keys read `stagingBucket` first and fall back to
 *   `prodReadOnlyBucket`.
 * - Private/writable staging prefixes (`users/`, `cache/tts/`, `discover/signals/`, etc.)
 *   remain strictly isolated to `stagingBucket` only.
 */
export function createStagingReadOnlyOverlayBucket(
  stagingBucket: R2Bucket,
  prodReadOnlyBucket: R2Bucket
): R2Bucket {
  async function getOverlay(key: string): Promise<R2ObjectBody | null>;
  async function getOverlay(
    key: string,
    options: { onlyIf: R2Conditional | Headers }
  ): Promise<R2ObjectBody | R2Object | null>;
  async function getOverlay(
    key: string,
    options?: { onlyIf: R2Conditional | Headers }
  ): Promise<R2ObjectBody | R2Object | null> {
    if (isProdAuthoritativeZoneAKey(key)) {
      const prodObj = options
        ? await prodReadOnlyBucket.get(key, options)
        : await prodReadOnlyBucket.get(key);
      if (prodObj !== null) {
        return prodObj;
      }
      return options
        ? stagingBucket.get(key, options)
        : stagingBucket.get(key);
    }
    const local = options
      ? await stagingBucket.get(key, options)
      : await stagingBucket.get(key);
    if (local !== null) {
      return local;
    }
    if (!isPublicZoneAReadThroughKey(key)) {
      return null;
    }
    return options
      ? prodReadOnlyBucket.get(key, options)
      : prodReadOnlyBucket.get(key);
  }

  return {
    get: getOverlay,
    async head(key: string): Promise<R2Object | null> {
      if (isProdAuthoritativeZoneAKey(key)) {
        const prodObj = await prodReadOnlyBucket.head(key);
        if (prodObj !== null) {
          return prodObj;
        }
        return stagingBucket.head(key);
      }
      const local = await stagingBucket.head(key);
      if (local !== null) {
        return local;
      }
      if (!isPublicZoneAReadThroughKey(key)) {
        return null;
      }
      return prodReadOnlyBucket.head(key);
    },
    put(key: string, value: unknown, options?: R2PutOptions): Promise<unknown> {
      return stagingBucket.put(key, value, options);
    },
    delete(keys: string | string[]): Promise<void> {
      return stagingBucket.delete(keys);
    },
    async list(options?: R2ListOptions): Promise<R2Objects> {
      if (!isPublicZoneAListPrefix(options?.prefix)) {
        return stagingBucket.list(options);
      }
      const [prodResult, stagingResult] = await Promise.all([
        prodReadOnlyBucket.list(options),
        stagingBucket.list(options),
      ]);
      const merged = new Map<string, R2Object>();
      for (const obj of stagingResult.objects) {
        if (isPublicZoneAReadThroughKey(obj.key)) merged.set(obj.key, obj);
      }
      for (const obj of prodResult.objects) {
        if (isPublicZoneAReadThroughKey(obj.key)) merged.set(obj.key, obj);
      }
      const objects = [...merged.values()].sort((a, b) => a.key.localeCompare(b.key));
      const truncated = Boolean(prodResult.truncated);
      return {
        objects,
        truncated,
        ...(truncated && prodResult.cursor ? { cursor: prodResult.cursor } : {}),
      };
    },
  };
}

export interface StagingIsolationEnv {
  READERPOD_ENVIRONMENT?: string;
  STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING?: string;
  DATABASE_URL?: string;
  CONTENT_BUCKET?: R2Bucket;
  PROD_PUBLIC_CONTENT_BUCKET?: R2Bucket;
}

export function isStagingEnvironment(env: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT">): boolean {
  return (env.READERPOD_ENVIRONMENT || "").trim().toLowerCase() === "staging";
}

/**
 * Applies the read-only Zone A R2 overlay when running in staging with both
 * `CONTENT_BUCKET` (staging writable) and `PROD_PUBLIC_CONTENT_BUCKET` (prod read-only).
 * Returns `env` untouched in production.
 */
export function applyStagingEnvironmentIsolation<T extends StagingIsolationEnv>(env: T): T {
  if (!isStagingEnvironment(env)) {
    return env;
  }
  if (!env.CONTENT_BUCKET || !env.PROD_PUBLIC_CONTENT_BUCKET) {
    return env;
  }
  return {
    ...env,
    CONTENT_BUCKET: createStagingReadOnlyOverlayBucket(
      env.CONTENT_BUCKET,
      env.PROD_PUBLIC_CONTENT_BUCKET
    ),
  };
}

/**
 * Fail-closed database guard for Staging containers.
 * Refuses to start Django in staging unless `DATABASE_URL` explicitly targets the
 * configured PlanetScale staging branch host substring (e.g. `11y9icfa49xj`).
 */
export function assertStagingDatabaseIsolation(
  env: Pick<StagingIsolationEnv, "READERPOD_ENVIRONMENT" | "STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING" | "DATABASE_URL">
): void {
  if (!isStagingEnvironment(env)) {
    return;
  }
  const expectedBranchToken = (env.STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING || "").trim();
  if (!expectedBranchToken) {
    throw new Error(
      "Staging safety guard: STAGING_EXPECTED_DB_BRANCH_HOST_SUBSTRING must be configured in staging."
    );
  }
  const dbUrl = (env.DATABASE_URL || "").trim();
  if (!dbUrl) {
    return;
  }
  let parsed: URL;
  try {
    parsed = new URL(dbUrl);
  } catch {
    throw new Error("Staging safety guard: DATABASE_URL is not a valid URL.");
  }
  const token = expectedBranchToken.toLowerCase();
  const username = parsed.username.toLowerCase();
  const hostname = parsed.hostname.toLowerCase();
  // PlanetScale for Postgres encodes the branch ID in the role username
  // (`<role>.<branch_id>@<region>.pg.psdb.cloud`) or in dedicated hostnames.
  const matchesBranch = username.endsWith(`.${token}`) || hostname.includes(token);
  if (!matchesBranch) {
    throw new Error(
      `Staging safety guard: refusing to boot staging Django container against DATABASE_URL (expected branch token '${expectedBranchToken}' in PlanetScale role username or host).`
    );
  }
}
