import { createRemoteJWKSet, customFetch, decodeJwt, decodeProtectedHeader, errors, jwtVerify } from "jose";

const ISSUER = "https://token.actions.githubusercontent.com";
const REPOSITORY = "alexj11324/readerpod";
const OWNER_ID = "183887963";
const REPOSITORY_ID = "1486452289";
const MAIN = "refs/heads/main";

const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const UTC_DAY = /^\d{4}-\d\d-\d\d$/;
const NUMERIC_ID = /^[1-9][0-9]{0,19}$/;
const GIT_SHA = /^[0-9a-f]{40}$/;
const ISO_UTC_SECOND = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/;
const DISPATCH_KEYS = "actor_id,day,head_sha,issued_at,kind,run_id,workflow_run_id";

export const MANUAL_COLLECTION_QUEUE = "readerpod-import-jobs";
export const MANUAL_ADMIT_WINDOW_MS = 15 * 60_000;

export interface ManualCollectionConfig {
  DISCOVER_MANUAL_COLLECTION_ENABLED?: string;
}

export interface ManualDiscoverDispatchBase {
  run_id: string;
  day: string;
  actor_id: string;
  workflow_run_id: string;
  issued_at: string;
  head_sha: string;
}

export type ManualDiscoverDispatchJob<K extends string = string> = ManualDiscoverDispatchBase & {
  kind: K;
};

export interface ManualDiscoverIdentityScope {
  readonly audiencePrefix: string;
  readonly workflowFile: string;
}

export const MANUAL_COLLECTION_IDENTITY_SCOPE: ManualDiscoverIdentityScope = {
  audiencePrefix: "urn:readerpod:discover:manual-collection",
  workflowFile: "readerpod-manual-discover-collect.yml",
};

export const MANUAL_PUBLISH_IDENTITY_SCOPE: ManualDiscoverIdentityScope = {
  audiencePrefix: "urn:readerpod:discover:manual-publish",
  workflowFile: "readerpod-manual-discover-publish.yml",
};

export class ManualIdentityUnavailable extends Error {
  readonly expiresAt: number;
  constructor(expiresAt: number) {
    super("manual_identity_keys_unavailable");
    this.expiresAt = expiresAt;
  }
}

class SigningKeysUnavailable extends Error {}

const encoder = new TextEncoder();

const keys = createRemoteJWKSet(new URL(ISSUER + "/.well-known/jwks"), {
  timeoutDuration: 5000,
  [customFetch]: async (url, options) => {
    try {
      const response = await fetch(url, options);
      if (response.status === 429 || response.status >= 500) throw new SigningKeysUnavailable();
      return response;
    } catch (error) {
      if (error instanceof TypeError || error instanceof SigningKeysUnavailable) throw new SigningKeysUnavailable();
      throw error;
    }
  },
});

type Dispatch = Pick<ManualDiscoverDispatchBase, "actor_id" | "workflow_run_id" | "head_sha" | "issued_at">;

export function isValidManualRunId(value: unknown): value is string {
  return typeof value === "string" && UUID_V4.test(value);
}

export function isValidManualDay(value: unknown): value is string {
  return typeof value === "string" && UTC_DAY.test(value);
}

export function sameManualDispatchJob<K extends string>(
  a: ManualDiscoverDispatchJob<K>,
  b: ManualDiscoverDispatchJob<K>,
): boolean {
  return a.run_id === b.run_id && a.actor_id === b.actor_id && a.workflow_run_id === b.workflow_run_id &&
    a.day === b.day && a.issued_at === b.issued_at && a.head_sha === b.head_sha && a.kind === b.kind;
}

export function isManualDispatchWellFormed<K extends string>(
  job: ManualDiscoverDispatchJob<K>,
  expectedKind: K,
): boolean {
  return Boolean(
    job && typeof job === "object" && Object.keys(job).sort().join(",") === DISPATCH_KEYS &&
    job.kind === expectedKind && Object.values(job).every(v => typeof v === "string") &&
    UUID_V4.test(job.run_id) && NUMERIC_ID.test(job.actor_id) &&
    NUMERIC_ID.test(job.workflow_run_id) && GIT_SHA.test(job.head_sha) &&
    ISO_UTC_SECOND.test(job.issued_at) &&
    job.issued_at.slice(0, 10) === job.day && Number.isFinite(Date.parse(job.issued_at)) &&
    Date.parse(job.issued_at) <= Date.now() + 30_000,
  );
}

export function isManualAdmissionOpen(job: Pick<ManualDiscoverDispatchBase, "issued_at">): boolean {
  return Date.now() - Date.parse(job.issued_at) < MANUAL_ADMIT_WINDOW_MS;
}

export function manualOwnerProofRetryDelay(
  job: Pick<ManualDiscoverDispatchBase, "issued_at">,
  error: ManualIdentityUnavailable,
): number | null {
  return Math.min(Date.parse(job.issued_at) + MANUAL_ADMIT_WINDOW_MS, error.expiresAt) - Date.now() > 45_000 ? 45 : null;
}

export async function deterministicManualRunID(workflowRunId: string): Promise<string> {
  const bytes = new Uint8Array(
    await crypto.subtle.digest("SHA-256", encoder.encode(REPOSITORY + ":" + workflowRunId)),
  ).slice(0, 16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = [...bytes].map(byte => byte.toString(16).padStart(2, "0")).join("");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

// Canonical fail-closed GitHub Actions OIDC verifier shared across owner-gated
// manual workflows. Each workflow binds its own audience prefix and exact
// workflow_ref so an assertion from one workflow can never replay as another.
export async function verifyGitHubActionsOidcIdentity(
  job: Dispatch,
  proof: unknown,
  scope: ManualDiscoverIdentityScope,
): Promise<boolean> {
  if (job.actor_id !== OWNER_ID || typeof proof !== "string" || proof.length > 8192 ||
      !/^[\w-]+\.[\w-]+\.[\w-]+$/.test(proof)) return false;
  let expiresAt = 0;
  try {
    const { kid } = decodeProtectedHeader(proof);
    if (!kid || !/^[\w-]{1,128}$/.test(kid)) return false;
    // An unverified expiry can only shorten a retry, never authorize storage.
    const hint = decodeJwt(proof).exp;
    if (!Number.isSafeInteger(hint) || !hint || hint * 1000 <= Date.now()) return false;
    expiresAt = hint * 1000;
    // The signed audience binds the workflow scope, original dispatch stamp, and UTC partition.
    const audience = `${scope.audiencePrefix}:${job.issued_at}`;
    const workflowRef = `${REPOSITORY}/.github/workflows/${scope.workflowFile}@${MAIN}`.toLowerCase();
    const { payload } = await jwtVerify(proof, keys, {
      issuer: ISSUER, audience, algorithms: ["RS256"],
      requiredClaims: ["iat", "exp", "nbf", "jti"],
    });
    const start = Date.parse(job.issued_at) / 1000;
    const issued = payload.iat;
    return payload.aud === audience && payload.environment === "production" &&
      payload.repository_id === REPOSITORY_ID && payload.repository_owner_id === OWNER_ID &&
      typeof payload.repository === "string" && payload.repository.toLowerCase() === REPOSITORY &&
      payload.actor_id === OWNER_ID && payload.run_id === job.workflow_run_id && payload.run_attempt === "1" &&
      payload.sha === job.head_sha && payload.ref === MAIN && payload.event_name === "workflow_dispatch" &&
      typeof payload.workflow_ref === "string" && payload.workflow_ref.toLowerCase() === workflowRef &&
      typeof issued === "number" && Number.isSafeInteger(issued) && issued >= start - 30 && issued <= start + 900 &&
      issued <= Date.now() / 1000 + 30 && hint > issued && hint - issued <= 600;
  } catch (error) {
    if (error instanceof SigningKeysUnavailable || error instanceof errors.JWKSTimeout) {
      throw new ManualIdentityUnavailable(expiresAt);
    }
    return false;
  }
}

// This authorization is only for admitting a new run. An admitted run stores
// its validated identity without the assertion and resumes its original scope.
export async function verifyManualDiscoverIdentity(job: Dispatch, proof: unknown): Promise<boolean> {
  return verifyGitHubActionsOidcIdentity(job, proof, MANUAL_COLLECTION_IDENTITY_SCOPE);
}

export async function verifyManualPublishIdentity(job: Dispatch, proof: unknown): Promise<boolean> {
  return verifyGitHubActionsOidcIdentity(job, proof, MANUAL_PUBLISH_IDENTITY_SCOPE);
}
