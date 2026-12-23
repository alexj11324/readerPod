// Shared with the SPA; no Worker bindings or server-only information.
export const stripePlans = ['plus-monthly', 'plus-yearly', 'pro-monthly', 'pro-yearly'] as const;
export type StripePlan = typeof stripePlans[number];
export type BillingMode = 'sandbox' | 'live';
export const BILLING_ORIGINS = {
  sandbox: 'https://readerpod-web-staging.orvilo-preview.workers.dev',
  live: 'https://app.getreaderpod.app',
} as const;
export const BILLING_PATHS = {
  sandbox: '/billing/sandbox-checkout',
  live: '/billing/checkout',
} as const;
export type PlanQuote = { plan: StripePlan; amount: number; currency: 'usd'; revision: string };
export type MembershipTier = 'free' | 'plus' | 'pro';
export type MembershipStatus = 'active' | 'grace_period' | 'expired';

export function isStripePlan(value: unknown): value is StripePlan {
  return stripePlans.some((plan) => plan === value);
}

export function isQuoteRevision(value: unknown): value is string {
  return typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);
}

export function managedCheckoutUrl(raw: unknown, id: unknown, mode: BillingMode): string | null {
  if (typeof raw !== 'string' || typeof id !== 'string' ||
      !new RegExp('^cs_' + (mode === 'live' ? 'live' : 'test') + '_[a-zA-Z0-9]{1,256}$').test(id)) return null;
  try {
    const url = new URL(raw);
    // Stripe has returned both of these hosted paths for Managed Payments.
    return url.origin === 'https://checkout.stripe.com' && !url.username && !url.password && !url.search &&
      (url.pathname === '/g/pay/' + id || url.pathname === '/c/pay/' + id) ? url.href : null;
  } catch { return null; }
}

export function membershipState(value: unknown): value is { tier: MembershipTier; status: MembershipStatus } {
  if (typeof value !== 'object' || !value) return false;
  const { tier, status } = value as Record<string, unknown>;
  return (tier === 'free' || tier === 'plus' || tier === 'pro') &&
    (status === 'active' || status === 'grace_period' || status === 'expired');
}
