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
    redirect: 'manual',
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
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(
    [config.mode, plan, id, price.currency, amount, price.recurring.interval].join(':'),
  ));
  const revision = Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, '0')).join('');
  return { plan, amount, currency: 'usd', revision };
}

export async function createStripeCheckout(args: {
  config: StripeConfig; subject: string; priceId: string; attempt: string; origin: string; expiresAt: number;
}): Promise<CreateResult> {
  const form = new URLSearchParams({
    mode: 'subscription',
    expires_at: String(args.expiresAt),
    client_reference_id: args.attempt,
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
    'Idempotency-Key': ['readerpod', 'managed_payments', args.attempt].join(':'),
  }, form);
  const requestId = stripeRequestId(response);
  if (!response.ok) {
    const result: unknown = await response.json().catch(() => null);
    return { status: isPreExecutionRejection(response.status, requestId, result) ? 'rejected' : 'unknown', requestId };
  }
  const checkout = await response.json() as StripeSession;
  if (!isBoundManagedSession(checkout, args.config.mode, args.subject, args.attempt) || checkout.status !== 'open') {
    return { status: 'unknown', requestId };
  }
  const url = managedCheckoutUrl(checkout.url, checkout.id, args.config.mode);
  return url ? { status: 'created', id: checkout.id, url } : { status: 'unknown', requestId };
}

type CreateResult = { status: 'created'; id: string; url: string } |
  { status: 'rejected' | 'unknown'; requestId?: string };

function stripeRequestId(response: Response): string | undefined {
  const id = response.headers.get('Request-Id');
  return id && /^req_[A-Za-z0-9]{1,128}$/.test(id) ? id : undefined;
}

function isPreExecutionRejection(status: number, requestId: string | undefined, value: unknown): boolean {
  if (status !== 400 || !requestId || !value || typeof value !== 'object') return false;
  const error = (value as { error?: { type?: unknown; code?: unknown; param?: unknown } }).error;
  const parameterValidation = error?.code === 'parameter_missing' || error?.code === 'parameter_unknown' ||
    error?.code === 'parameter_invalid_empty' || error?.code === 'parameter_invalid_integer';
  return error?.type === 'invalid_request_error' && parameterValidation &&
    typeof error.param === 'string' && new Set([
      'expires_at', 'mode', 'client_reference_id', 'success_url', 'cancel_url', 'line_items[0][price]',
      'line_items[0][quantity]', 'managed_payments', 'managed_payments[enabled]',
    ]).has(error.param);
}

type StripeSession = {
  id?: string; url?: string; livemode?: boolean; mode?: string; status?: string; subscription?: string;
  client_reference_id?: string;
  automatic_tax?: unknown; managed_payments?: { enabled?: boolean };
  metadata?: { readerpod_app_user_id?: string };
};

// The request must not enable Stripe Tax. The Managed Payments response may
// independently enable Stripe-owned tax calculation before billing address is
// known. This does not establish final tax, coverage, or payment.
function hasCompatibleManagedTax(value: unknown): boolean {
  if (value == null) return true;
  if (typeof value !== 'object' || Array.isArray(value)) return false;
  const { enabled, provider, liability } = value as Record<string, unknown>;
  if (enabled !== undefined && typeof enabled !== 'boolean') return false;
  if (provider != null && provider !== 'stripe') return false;
  if (liability != null) {
    if (typeof liability !== 'object' || Array.isArray(liability) ||
        (liability as { type?: unknown }).type !== 'stripe' ||
        (liability as { account?: unknown }).account != null) return false;
  }
  return enabled !== true || (provider === 'stripe' && liability != null);
}

function isBoundManagedSession(session: StripeSession, mode: BillingMode, subject: string, reference: string):
    session is StripeSession & { id: string } {
  const env = mode === 'live' ? 'live' : 'test';
  return typeof session.id === 'string' && new RegExp('^cs_' + env + '_[A-Za-z0-9]{1,256}$').test(session.id) &&
    session.livemode === (mode === 'live') && session.mode === 'subscription' &&
    session.client_reference_id === reference && session.metadata?.readerpod_app_user_id === subject &&
    session.managed_payments?.enabled === true && hasCompatibleManagedTax(session.automatic_tax);
}

// Recovery accepts only a positive Stripe match for this server attempt;
// missing, partial, or paginated-out results do not clear the hold.
export async function recoverStripeSession(config: StripeConfig, subject: string, reference: string, createdAt: number) {
  const query = new URLSearchParams({
    'created[gte]': String(createdAt - 60),
    'created[lte]': String(createdAt + 6 * 60),
    limit: '25',
  });
  const response = await stripeRequest('checkout/sessions?' + query, config);
  if (!response.ok) return null;
  const page = await response.json() as { data?: StripeSession[] };
  if (!Array.isArray(page.data)) return null;
  const matching = page.data.filter(session => session && isBoundManagedSession(session, config.mode, subject, reference));
  return matching.length === 1 ? matching[0].id! : null;
}

export async function existingCheckout(config: StripeConfig, subject: string, id: string, reference: string):
    Promise<{ status: 'open'; id: string; url: string } | { status: 'terminal' | 'blocked' }> {
  if (!/^cs_(?:test|live)_[A-Za-z0-9]{1,256}$/.test(id)) return { status: 'blocked' };
  const response = await stripeRequest('checkout/sessions/' + id, config);
  if (!response.ok) return { status: 'blocked' };
  const session = await response.json() as StripeSession;
  if (session.id !== id || !isBoundManagedSession(session, config.mode, subject, reference)) return { status: 'blocked' };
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
