export const DJANGO_MEMBERSHIP_HEADER = "X-ReaderPod-Membership";
// ReaderPod's public RevenueCat project ID. Never select a billing project from a request.
const READERPOD_REVENUECAT_PROJECT_ID = "proj8db184ba";
// Canonical RevenueCat internal product ID -> App Store store_identifier map for proj8db184ba.
// Live RevenueCat V2 /customers/{id}/subscriptions returns entitlement objects without embedded
// product arrays; map known ReaderPod SKUs without requiring extra project-config key scopes.
const READERPOD_REVENUECAT_STORE_IDENTIFIERS: Readonly<Record<string, string>> = {
  prod8bad01ace2: "app.readerpod.plus.monthly",
  prodc4022326c7: "app.readerpod.plus.annual",
  prodf55253bdbf: "app.readerpod.pro.monthly",
  prodccf07e272d: "app.readerpod.pro.annual",
};

// Isolated ReaderPod Dev Test Store product IDs (`appc2da5b5e20` in `proj8db184ba`).
// Strictly gated on `environment === "sandbox"` — NEVER accepted in production.
const READERPOD_REVENUECAT_SANDBOX_STORE_IDENTIFIERS: Readonly<Record<string, string>> = {
  prode21dfe2485: "app.readerpod.ios.dev.plus.monthly",
  prod40e8f3f107: "app.readerpod.ios.dev.plus.annual",
  prod8e038fe40a: "app.readerpod.ios.dev.pro.monthly",
  prodcd510f0b67: "app.readerpod.ios.dev.pro.annual",
};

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

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

/** Null means the authority was unavailable, not that it verified Free. */
export async function verifiedRevenueCatMembership(
  userId: string,
  secret: string,
  environment: PurchaseEnvironment,
  fetcher: (url: string, init: RequestInit) => Promise<Response> = fetch,
): Promise<MembershipSnapshot | null> {
  // V2 list-subscriptions is read-only. V1 GET subscribers can create an empty customer.
  // This V2 resource also represents granted promotional entitlements as subscriptions.
  const url = new URL(`https://api.revenuecat.com/v2/projects/${READERPOD_REVENUECAT_PROJECT_ID}/customers/${encodeURIComponent(userId)}/subscriptions`);
  url.searchParams.set("environment", environment);
  url.searchParams.set("limit", "100");
  const headers = { Authorization: `Bearer ${secret}`, Accept: "application/json" };
  const signal = AbortSignal.timeout(3500);
  let best = FREE_MEMBERSHIP;
  const cursors = new Set<string>();

  try {
    for (;;) {
      const response = await fetcher(url.toString(), { headers, signal, redirect: "error" });
      if (response.status === 404 && cursors.size === 0) {
        const error = record(await response.json());
        // An invalid project or URL must not turn an entire account base into Free.
        return error?.type === "resource_missing" &&
          error.message === "Could not find customer ID associated with this project" ? FREE_MEMBERSHIP : null;
      }
      if (!response.ok) return null;
      const page = record(await response.json());
      if (!Array.isArray(page?.items)) return null;

      for (const item of page.items) {
        const subscription = record(item);
        if (!subscription || typeof subscription.gives_access !== "boolean" ||
            (subscription.environment !== "production" && subscription.environment !== "sandbox")) return null;
        if (subscription.environment !== environment || !subscription.gives_access) continue;
        const entitlements = record(subscription.entitlements)?.items;
        if (!Array.isArray(entitlements)) return null;
        for (const candidate of entitlements) {
          const entitlement = record(candidate);
          const rawKey = entitlement?.lookup_key;
          const stripeSandbox = environment === "sandbox" && subscription.store === "stripe";
          const tier: "pro" | "plus" | null =
            rawKey === "pro" || (environment === "sandbox" && rawKey === "dev_pro") ||
              (stripeSandbox && rawKey === "web_sandbox_pro")
              ? "pro"
              : rawKey === "plus" || (environment === "sandbox" && rawKey === "dev_plus") ||
                (stripeSandbox && rawKey === "web_sandbox_plus")
                ? "plus"
                : null;
          if (!tier || (tier === "plus" && best.tier === "plus")) continue;
          const products = record(entitlement?.products)?.items;
          const product = subscription.product_id && Array.isArray(products)
            ? products.map(record).find(item => item?.id === subscription.product_id)
            : null;
          // Keep the existing public App Store identifier, never RevenueCat's internal ID.
          const mappedProductId = typeof subscription.product_id === "string"
            ? READERPOD_REVENUECAT_STORE_IDENTIFIERS[subscription.product_id]
              ?? (environment === "sandbox" ? READERPOD_REVENUECAT_SANDBOX_STORE_IDENTIFIERS[subscription.product_id] : undefined)
              ?? null
            : null;
          const productId = typeof product?.store_identifier === "string"
            ? product.store_identifier
            : mappedProductId;
          const rawExpiresAt = typeof subscription.ends_at === "number"
            ? subscription.ends_at
            : typeof subscription.current_period_ends_at === "number"
              ? subscription.current_period_ends_at
              : null;
          best = {
            tier,
            status: subscription.status === "in_grace_period" ? "grace_period" : "active",
            product_id: productId,
            expires_at: rawExpiresAt !== null ? new Date(rawExpiresAt).toISOString() : null,
            // V2 does not return a separately authenticated grace deadline.
            grace_period_expires_at: null,
          };
          if (tier === "pro") return best;
        }
      }

      if (!page.next_page) return best;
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
