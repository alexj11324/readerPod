// Stripe hosts billing details, taxation and payment. No card data reaches ReaderPod.
export const stripePlans = ['plus-monthly', 'plus-yearly', 'pro-monthly', 'pro-yearly'] as const;
export type StripePlan = typeof stripePlans[number];

export function isStripePlan(value: string | null): value is StripePlan {
  return stripePlans.some((plan) => value === plan);
}

function configuredPrice(catalog: string | undefined, plan: StripePlan): string | null {
  try {
    const prices = JSON.parse(catalog || '{}') as Record<string, unknown>;
    const ids = stripePlans.map((name) => prices[name]);
    if (ids.some((id) => typeof id !== 'string' || !/^price_[A-Za-z0-9]{10,128}$/.test(id)) ||
        new Set(ids).size !== stripePlans.length) return null;
    return prices[plan] as string;
  } catch {
    return null;
  }
}

export function validCheckoutAttempt(value: string | null): value is string {
  return !!value && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(value);
}

export async function createStripeSandboxCheckout(args: {
  subject: string;
  plan: StripePlan;
  attempt: string;
  stagingOrigin: string;
  catalog?: string;
  restrictedKey?: string;
}): Promise<string | null> {
  const price = configuredPrice(args.catalog, args.plan);
  if (!price || !args.restrictedKey?.startsWith('rk_test_')) return null;
  const form = new URLSearchParams({
    mode: 'subscription',
    'line_items[0][price]': price,
    'line_items[0][quantity]': '1',
    'automatic_tax[enabled]': 'true',
    billing_address_collection: 'required',
    'metadata[readerpod_app_user_id]': args.subject,
    'subscription_data[metadata][readerpod_app_user_id]': args.subject,
    success_url: args.stagingOrigin + '/membership?result=submitted',
    cancel_url: args.stagingOrigin + '/membership?result=canceled',
  });
  const response = await fetch('https://api.stripe.com/v1/checkout/sessions', {
    method: 'POST',
    redirect: 'error',
    headers: {
      Authorization: 'Bearer ' + args.restrictedKey,
      'Content-Type': 'application/x-www-form-urlencoded',
      'Stripe-Version': '2026-12-16.endive',
      'Idempotency-Key': ['readerpod', args.subject, args.plan, args.attempt].join(':'),
    },
    body: form,
    signal: AbortSignal.timeout(8000),
  });
  if (!response.ok) return null;
  const checkout = await response.json() as {
    id?: string; url?: string; livemode?: boolean; automatic_tax?: { enabled?: boolean };
  };
  if (checkout.livemode !== false || !checkout.id?.startsWith('cs_test_') ||
      checkout.automatic_tax?.enabled !== true || !checkout.url) return null;
  const result = new URL(checkout.url);
  return result.origin === 'https://checkout.stripe.com' && !result.username && !result.password &&
    result.pathname.startsWith('/c/pay/cs_test_') ? result.href : null;
}
