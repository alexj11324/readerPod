import { createRemoteJWKSet, customFetch, decodeJwt, decodeProtectedHeader, errors, jwtVerify } from "jose";

const ISSUER = "https://token.actions.githubusercontent.com";
const AUDIENCE = "urn:readerpod:discover:manual-collection";
const REPOSITORY = "alexj11324/readerpod";
const OWNER_ID = "183887963";
const REPOSITORY_ID = "1486452289";
const MAIN = "refs/heads/main";
const WORKFLOW_REF = `${REPOSITORY}/.github/workflows/readerpod-manual-discover-collect.yml@${MAIN}`;

export class ManualIdentityUnavailable extends Error {
  readonly expiresAt: number;
  constructor(expiresAt: number) {
    super("manual_identity_keys_unavailable");
    this.expiresAt = expiresAt;
  }
}

class SigningKeysUnavailable extends Error {}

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

type Dispatch = { actor_id: string; workflow_run_id: string; head_sha: string; issued_at: string };

// This authorization is only for admitting a new run. An admitted run stores
// its validated identity without the assertion and resumes its original scope.
export async function verifyManualDiscoverIdentity(job: Dispatch, proof: unknown) {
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
    // The signed audience binds the original dispatch stamp and UTC partition.
    const audience = `${AUDIENCE}:${job.issued_at}`;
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
      typeof payload.workflow_ref === "string" && payload.workflow_ref.toLowerCase() === WORKFLOW_REF &&
      typeof issued === "number" && Number.isSafeInteger(issued) && issued >= start - 30 && issued <= start + 900 &&
      issued <= Date.now() / 1000 + 30 && hint > issued && hint - issued <= 600;
  } catch (error) {
    if (error instanceof SigningKeysUnavailable || error instanceof errors.JWKSTimeout) {
      throw new ManualIdentityUnavailable(expiresAt);
    }
    return false;
  }
}
