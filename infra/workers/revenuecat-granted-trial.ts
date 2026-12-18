/** ReaderPod #612: eligibility may trigger a grant; only RevenueCat can confirm access. */
import {
  READERPOD_REVENUECAT_PROJECT_ID, readRevenueCatAccess, type RevenueCatAccess, type RevenueCatMembershipEnv,
} from "./revenuecat-membership";

// Verified in ReaderPod’s RevenueCat entitlement catalog; resource IDs are public metadata.
export const READERPOD_PRO_GRANT_ENTITLEMENT_ID = "entlc77f224f4a";

export interface GrantedTrialEnv extends RevenueCatMembershipEnv {
  REVENUECAT_GRANTED_TRIALS_ENABLED?: string;
  /** A separately provisioned server-only customer writer, never the membership reader. */
  REVENUECAT_TRIAL_GRANT_WRITE_KEY?: string;
  CLERK_ISSUER?: string;
}

export function grantsEnabled(env: GrantedTrialEnv): boolean {
  return env.REVENUECAT_GRANTED_TRIALS_ENABLED === "true" || env.REVENUECAT_GRANTED_TRIALS_ENABLED === "read_only";
}

export function grantWritesEnabled(env: GrantedTrialEnv): boolean {
  return env.REVENUECAT_GRANTED_TRIALS_ENABLED === "true";
}

/** Deliberately no default for either environment: an unconfigured test worker cannot write. */
export function productionGrantContext(env: GrantedTrialEnv): boolean {
  return grantsEnabled(env) && env.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED === "true" &&
    env.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT === "production" &&
    env.CLERK_ISSUER === "https://clerk.getreaderpod.app";
}

export type TrialClaimWindow = { expiresAtMs: number; delivered: boolean };
export type GrantResult = "disabled" | "ineligible" | "unavailable" | "pending" | "unchanged" | "accepted";
type Requester = (url: string, init: RequestInit) => Promise<Response>;

export async function claimComplimentaryPro(params: {
  env: GrantedTrialEnv;
  /** Only an admitted Clerk owner; never from a form, receipt, webhook or SDK alias. */
  owner: string;
  access: RevenueCatAccess | null;
  verifyProductionInstall: () => Promise<boolean | null>;
  claimWindow: () => Promise<TrialClaimWindow | null>;
  markDelivered: () => Promise<void>;
  request?: Requester;
  nowMs?: number;
}): Promise<GrantResult> {
  const {env, owner, access} = params;
  if (!grantWritesEnabled(env)) return "disabled";
  if (!productionGrantContext(env) || !owner || owner.startsWith("$RCAnonymousID:")) return "ineligible";
  if (!access || !access.customerExists) return "unavailable";
  if (access.membership.tier !== "free" || access.priorProGrant) return "unchanged";
  if (!access.historyComplete) return "unavailable";
  const key = env.REVENUECAT_TRIAL_GRANT_WRITE_KEY?.trim();
  if (!key || key === env.REVENUECAT_DJANGO_READ_ONLY_API_KEY?.trim()) return "unavailable";
  try {
    const verified = await params.verifyProductionInstall();
    if (verified === null) return "unavailable";
    if (!verified) return "ineligible";
    const window = await params.claimWindow();
    if (!window) return "unavailable";
    if (!Number.isSafeInteger(window.expiresAtMs) || window.expiresAtMs <= (params.nowMs ?? Date.now())) return "unchanged";
    if (window.delivered) return "pending";
    const url = `https://api.revenuecat.com/v2/projects/${READERPOD_REVENUECAT_PROJECT_ID}/customers/${encodeURIComponent(owner)}/actions/grant_entitlement`;
    // Same account, same entitlement, *same absolute deadline* after a timeout or crash:
    // RevenueCat ignores duplicate grants at that expiry. Never retry with now + seven days.
    const response = await (params.request ?? fetch)(url, {
      method: "POST", headers: {Authorization: `Bearer ${key}`, "Content-Type": "application/json"},
      body: JSON.stringify({entitlement_id: READERPOD_PRO_GRANT_ENTITLEMENT_ID, expires_at: window.expiresAtMs}),
      redirect: "error", signal: AbortSignal.timeout(3500),
    });
    if (!response.ok) return "unavailable";
    await params.markDelivered();
    return "accepted";
  } catch {
    return "unavailable";
  }
}

/** No V1, cross-store cache, stale ledger or fallback grants in this provider-only mode. */
export async function authoritativeGrantedAccess(
  env: GrantedTrialEnv, owner: string | undefined, request?: Requester,
): Promise<RevenueCatAccess | null> {
  const readKey = env.REVENUECAT_DJANGO_READ_ONLY_API_KEY?.trim();
  if (!productionGrantContext(env) || !readKey || !owner) return null;
  const access = await readRevenueCatAccess(owner, readKey, "production", request);
  // The signed-in SDK first identifies the Clerk subject. A record not synced yet is not verified Free.
  return access?.customerExists ? access : null;
}
