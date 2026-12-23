import { managedCheckoutUrl, stripePlans, type BillingMode, type PlanQuote, type StripePlan } from './checkout-contract';

export type StripeConfig = { mode: BillingMode; key: string; catalog: Record<StripePlan, string> };
export function stripeConfig(mode: BillingMode, key?: string, catalog?: string): StripeConfig | null {
  if (!key?.startsWith(mode === 'live' ? 'rk_live_' : 'rk_test_')) return null;
  try {
    const prices = JSON.parse(catalog || '{}') as Record<string, unknown>;
    if (!prices || Object.keys(prices).length !== stripePlans.length) return null;
    const ids = stripePlans.map((plan) => prices[plan]);
    if (ids.some((id) => typeof id !== 'string' || !/^price_[A-Za-z0-9]{10,128}$/.test(id)) ||
        new Set(ids).size !== stripePlans.length) return null;
    return { mode, key, catalog: prices as StripeConfig['catalog'] };
  } catch { return null; }
}

function stripeRequest(path: string, config: StripeConfig, headers: Record<string, string> = {}, body?: URLSearchParams) {
  return fetch('https://api.stripe.com/v1/' + path, {
    method: body ? 'POST' : 'GET',
    redirect: 'error',
    headers: {
      Authorization: 'Bearer ' + config.key,
      'Stripe-Version': '2026-12-16.endive',
      ...headers,
    },
    body,
    signal: AbortSignal.timeout(8000),
  });
}

export async function stripePrice(config: StripeConfig, plan: StripePlan): Promise<PlanQuote | null> {
  const id = config.catalog[plan];
  const response = await stripeRequest('prices/' + id, config);
  if (!response.ok) return null;
  const price = await response.json() as {
    id?: string; livemode?: boolean; active?: boolean; type?: string; currency?: string;
    unit_amount?: number; recurring?: { interval?: string; interval_count?: number; usage_type?: string };
  };
  const amount = price.unit_amount;
  if (price.id !== id || price.livemode !== (config.mode === 'live') || price.active !== true ||
      price.type !== 'recurring' || price.currency !== 'usd' || typeof amount !== 'number' ||
      !Number.isSafeInteger(amount) || amount <= 0 || price.recurring?.interval_count !== 1 ||
      price.recurring?.usage_type !== 'licensed' ||
      price.recurring.interval !== (plan.endsWith('-yearly') ? 'year' : 'month')) return null;
  return { plan, amount, currency: 'usd' };
}

export async function createStripeCheckout(args: {
  config: StripeConfig; subject: string; priceId: string; attempt: string; origin: string; expiresAt: number;
}): Promise<{ id: string; url: string } | null> {
  const form = new URLSearchParams({
    mode: 'subscription',
    expires_at: String(args.expiresAt),
    'line_items[0][price]': args.priceId,
    'line_items[0][quantity]': '1',
    'managed_payments[enabled]': 'true',
    'metadata[readerpod_app_user_id]': args.subject,
    'subscription_data[metadata][readerpod_app_user_id]': args.subject,
    success_url: args.origin + '/membership?result=submitted',
    cancel_url: args.origin + '/membership?result=canceled',
  });
  const response = await stripeRequest('checkout/sessions', args.config, {
    'Content-Type': 'application/x-www-form-urlencoded',
    'Idempotency-Key': ['readerpod', 'managed_payments', args.subject, args.attempt].join(':'),
  }, form);
  if (!response.ok) return null;
  const checkout = await response.json() as StripeSession;
  if (checkout.livemode !== (args.config.mode === 'live') || checkout.managed_payments?.enabled !== true ||
      checkout.automatic_tax?.enabled === true || checkout.mode !== 'subscription' || checkout.status !== 'open' ||
      checkout.metadata?.readerpod_app_user_id !== args.subject || typeof checkout.id !== 'string') return null;
  const url = managedCheckoutUrl(checkout.url, checkout.id, args.config.mode);
  return url ? { id: checkout.id, url } : null;
}

type StripeSession = {
  id?: string; url?: string; livemode?: boolean; mode?: string; status?: string; subscription?: string;
  automatic_tax?: { enabled?: boolean }; managed_payments?: { enabled?: boolean };
  metadata?: { readerpod_app_user_id?: string };
};

export async function existingCheckout(config: StripeConfig, subject: string, id: string):
    Promise<{ status: 'open'; id: string; url: string } | { status: 'terminal' | 'blocked' }> {
  if (!/^cs_(?:test|live)_[A-Za-z0-9]{1,256}$/.test(id)) return { status: 'blocked' };
  const response = await stripeRequest('checkout/sessions/' + id, config);
  if (!response.ok) return { status: 'blocked' };
  const session = await response.json() as StripeSession;
  if (session.id !== id || session.livemode !== (config.mode === 'live') || session.mode !== 'subscription' ||
      session.metadata?.readerpod_app_user_id !== subject || session.managed_payments?.enabled !== true ||
      session.automatic_tax?.enabled === true) return { status: 'blocked' };
  if (session.status === 'expired' && !session.subscription) return { status: 'terminal' };
  if (session.status === 'open') {
    const url = managedCheckoutUrl(session.url, id, config.mode);
    if (url) return { status: 'open', id, url };
  }
  if (session.status === 'complete' && typeof session.subscription === 'string' &&
      /^sub_[A-Za-z0-9]{1,256}$/.test(session.subscription)) {
    const response = await stripeRequest('subscriptions/' + session.subscription, config);
    if (response.ok) {
      const subscription = await response.json() as { id?: string; livemode?: boolean; status?: string;
        metadata?: { readerpod_app_user_id?: string } };
      if (subscription.id === session.subscription && subscription.livemode === (config.mode === 'live') &&
          subscription.metadata?.readerpod_app_user_id === subject &&
          (subscription.status === 'canceled' || subscription.status === 'incomplete_expired')) {
        return { status: 'terminal' };
      }
    }
  }
  return { status: 'blocked' };
}
