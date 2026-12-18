export const DJANGO_MEMBERSHIP_HEADER = "X-ReaderPod-Membership";
// ReaderPod's public RevenueCat project ID. Never select a billing project from a request.
export const READERPOD_REVENUECAT_PROJECT_ID = "proj8db184ba";

export type PurchaseEnvironment = "production" | "sandbox";
export interface RevenueCatMembershipEnv {
  REVENUECAT_DJANGO_READ_ONLY_API_KEY?: string;
  REVENUECAT_DJANGO_MEMBERSHIP_ENABLED?: "true" | "false";
  REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT?: PurchaseEnvironment;
}

export function revenueCatV2Enabled(env?: RevenueCatMembershipEnv): boolean {
  return env?.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED === "true";
}

export function revenueCatPurchaseEnvironment(env: RevenueCatMembershipEnv): PurchaseEnvironment {
  return env.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT === "sandbox" ? "sandbox" : "production";
}

export type MembershipSnapshot = {
  tier: "free" | "plus" | "pro";
  status: "active" | "grace_period" | "expired";
  product_id: string | null;
  expires_at: string | null;
  grace_period_expires_at: string | null;
};

const FREE_MEMBERSHIP: MembershipSnapshot = {
  tier: "free",
  status: "expired",
  product_id: null,
  expires_at: null,
  grace_period_expires_at: null,
};

export interface RevenueCatAccess {
  membership: MembershipSnapshot;
  /** Separate billing from access; a grant has no Apple subscription. */
  paidTier: MembershipSnapshot["tier"];
  source: "store" | "complimentary" | null;
  priorProGrant: boolean;
  startsAtMs: number | null;
  customerExists: boolean;
  historyComplete: boolean;
}

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

/** Null means the authority was unavailable, not that it verified Free. */
export async function readRevenueCatAccess(
  userId: string,
  secret: string,
  environment: PurchaseEnvironment,
  fetcher: (url: string, init: RequestInit) => Promise<Response> = fetch,
): Promise<RevenueCatAccess | null> {
  // V2 list-subscriptions is read-only. V1 GET subscribers can create an empty customer.
  // This V2 resource also represents granted promotional entitlements as subscriptions.
  const url = new URL(`https://api.revenuecat.com/v2/projects/${READERPOD_REVENUECAT_PROJECT_ID}/customers/${encodeURIComponent(userId)}/subscriptions`);
  url.searchParams.set("environment", environment);
  url.searchParams.set("limit", "100");
  const headers = { Authorization: `Bearer ${secret}`, Accept: "application/json" };
  const signal = AbortSignal.timeout(3500);
  const result: RevenueCatAccess = {
    membership: FREE_MEMBERSHIP, paidTier: "free", source: null,
    priorProGrant: false, startsAtMs: null, customerExists: true, historyComplete: true,
  };
  const rank = {free: 0, plus: 1, pro: 2};
  const cursors = new Set<string>();

  try {
    for (;;) {
      const response = await fetcher(url.toString(), { headers, signal, redirect: "error" });
      if (response.status === 404 && cursors.size === 0) {
        const error = record(await response.json());
        // An invalid project or URL must not turn an entire account base into Free.
        return error?.type === "resource_missing" &&
          error.message === "Could not find customer ID associated with this project" ? {...result, customerExists: false} : null;
      }
      if (!response.ok) return null;
      const page = record(await response.json());
      if (!Array.isArray(page?.items)) return null;

      for (const item of page.items) {
        const subscription = record(item);
        if (!subscription || typeof subscription.gives_access !== "boolean" ||
            (subscription.environment !== "production" && subscription.environment !== "sandbox")) return null;
        if (subscription.environment !== environment) continue;
        if (typeof subscription.store !== "string" || subscription.store.length === 0 ||
            record(subscription.entitlements)?.next_page) result.historyComplete = false;
        const promotional = subscription.store === "promotional";
        if (!promotional && !subscription.gives_access) continue;
        const entitlements = record(subscription.entitlements)?.items;
        if (!Array.isArray(entitlements)) return null;
        for (const candidate of entitlements) {
          const entitlement = record(candidate);
          const tier = entitlement?.lookup_key;
          if (tier !== "pro" && tier !== "plus") continue;
          if (promotional && tier === "pro") result.priorProGrant = true;
          if (!subscription.gives_access) continue;
          if (!promotional && rank[tier] > rank[result.paidTier]) result.paidTier = tier;
          // A paid subscription wins same-tier ties even when the grant is listed first.
          if (rank[tier] < rank[result.membership.tier] ||
              (tier === result.membership.tier && result.source === "store")) continue;
          // Multiple concurrent grants never shorten the displayed provider-confirmed end.
          if (tier === result.membership.tier && result.source === "complimentary" && promotional &&
              (result.membership.expires_at === null ||
               (typeof subscription.ends_at === "number" && Date.parse(result.membership.expires_at) >= subscription.ends_at))) continue;
          const products = record(entitlement?.products)?.items;
          const product = subscription.product_id && Array.isArray(products)
            ? products.map(record).find(item => item?.id === subscription.product_id)
            : null;
          // Keep the existing public App Store identifier, not RevenueCat's internal ID.
          const productId = typeof product?.store_identifier === "string" ? product.store_identifier : null;
          result.startsAtMs = typeof subscription.starts_at === "number" ? subscription.starts_at : null;
          result.source = promotional ? "complimentary" : "store";
          result.membership = {
            tier,
            status: subscription.status === "in_grace_period" ? "grace_period" : "active",
            product_id: productId,
            expires_at: typeof subscription.ends_at === "number" ? new Date(subscription.ends_at).toISOString() : null,
            // V2 does not return a separately authenticated grace deadline.
            grace_period_expires_at: null,
          };
          if (tier === "pro" && !promotional) return result;
        }
      }

      if (!page.next_page) return result;
      if (typeof page.next_page !== "string") return null;
      const next = new URL(page.next_page, url);
      const cursor = next.searchParams.get("starting_after");
      if (!cursor || cursors.has(cursor)) return null;
      cursors.add(cursor);
      // Advance only the provider's opaque cursor, never follow a returned host/path.
      url.searchParams.set("starting_after", cursor);
    }
  } catch {
    return null;
  }
}

export async function verifiedRevenueCatMembership(
  userId: string, secret: string, environment: PurchaseEnvironment,
  fetcher: (url: string, init: RequestInit) => Promise<Response> = fetch,
): Promise<MembershipSnapshot | null> {
  return (await readRevenueCatAccess(userId, secret, environment, fetcher))?.membership ?? null;
}

export function needsDjangoMembership(method: string, path: string): boolean {
  if (method === "GET") {
    return path === "/v1/sync/entitlements/me" ||
      path === "/v1/reader-audio/audio/quota" || path === "/v1/co-reader/co-reader/quota";
  }
  return method === "POST" && (
    path === "/v1/sync/entitlements/sync" || path === "/v1/reader-audio/audio/tracks" ||
    /^\/v1\/reader-audio\/audio\/tracks\/[^/]+\/segments\/\d+\/retry$/.test(path) ||
    path === "/v1/extended/audio/ai-podcasts" ||
    /^\/v1\/co-reader\/co-reader\/threads\/[^/]+\/messages$/.test(path)
  );
}
