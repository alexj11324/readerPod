import type { WorkerEnv } from './worker';
import { BILLING_ORIGINS, isQuoteRevision, isStripePlan, membershipState, stripePlans, managedCheckoutUrl, type BillingMode } from './checkout-contract';
import { stripeConfig, stripePrice } from './stripe-checkout';

const headers = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'private, no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
  Vary: 'Authorization',
};
const json = (body: object, status: number) =>
  new Response(JSON.stringify(body), { status, headers });

export async function billingCheckout(request: Request, env: WorkerEnv, mode: BillingMode): Promise<Response> {
  const requestUrl = new URL(request.url);
  const origin = BILLING_ORIGINS[mode];
  const live = mode === 'live';
  if (requestUrl.origin !== origin || env.PUBLIC_APP_ORIGIN !== origin ||
      (live && env.STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED !== 'true')) {
    return json({ code: 'checkout_unavailable' }, 404);
  }
  const post = request.method === 'POST';
  const originHeader = request.headers.get('Origin');
  if ((!post && request.method !== 'GET') || (post ? originHeader !== origin : originHeader && originHeader !== origin) || requestUrl.search) {
    return json({ code: 'checkout_unavailable' }, 403);
  }
  const plan = request.headers.get('X-ReaderPod-Checkout-Plan');
  const revision = request.headers.get('X-ReaderPod-Checkout-Quote');
  if (post && (!isStripePlan(plan) || !isQuoteRevision(revision))) {
    return json({ code: 'checkout_unavailable' }, 400);
  }
  const authorization = request.headers.get('Authorization') ?? '';
  if (authorization.length > 8192 || !/^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(authorization)) {
    return json({ code: 'sign_in_required' }, 401);
  }
  try {
    const result = await env.API_GATEWAY.fetch(new Request(origin + '/v1/sync/entitlements/me', {
      headers: { Authorization: authorization, Accept: 'application/json', 'X-ReaderPod-Billing-Admission': 'v1' },
      redirect: 'manual',
    }));
    if (result.status === 401 || result.status === 403) return json({ code: 'sign_in_required' }, 401);
    if (result.status !== 200) return json({ code: 'membership_could_not_be_verified' }, 503);
    const membership: unknown = await result.json();
    if (!membershipState(membership)) return json({ code: 'membership_could_not_be_verified' }, 503);
    const { subject, environment } = membership as typeof membership & { subject?: unknown; environment?: unknown };
    if (typeof subject !== 'string' || !/^user_[A-Za-z0-9]{8,128}$/.test(subject) ||
        environment !== (live ? 'production' : 'sandbox')) {
      return json({ code: 'membership_could_not_be_verified' }, 503);
    }
    if (!live && !(env.RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS ?? '').split(',').map(s => s.trim()).includes(subject)) {
      return json({ code: 'checkout_unavailable' }, 403);
    }
    const access = { tier: membership.tier, status: membership.status };
    if (membership.tier !== 'free' && membership.status !== 'expired') {
      return post ? json({ code: 'existing_membership' }, 409) : json({ ...access, plans: [] }, 200);
    }
    const config = stripeConfig(mode,
      live ? env.STRIPE_LIVE_RESTRICTED_KEY : env.STRIPE_SANDBOX_RESTRICTED_KEY,
      live ? env.STRIPE_LIVE_PRICE_CATALOG : env.STRIPE_SANDBOX_PRICE_CATALOG);
    if (!config || !env.BILLING_CHECKOUT_SLOTS) return json({ code: 'checkout_unavailable' }, 503);
    if (!post) {
      const plans = await Promise.all(stripePlans.map(item => stripePrice(config, item)));
      return plans.every(item => item !== null) ? json({ ...access, plans }, 200)
        : json({ code: 'checkout_unavailable' }, 503);
    }
    if (!isStripePlan(plan)) {
      return json({ code: 'checkout_unavailable' }, 503);
    }
    const slot = env.BILLING_CHECKOUT_SLOTS.get(env.BILLING_CHECKOUT_SLOTS.idFromName(subject));
    const outcome = await slot.fetch(new Request('https://internal.readerpod/checkout', {
      method: 'POST', body: JSON.stringify({ subject, plan, mode, revision }),
    }));
    if (outcome.status === 409) {
      const { code } = await outcome.json() as { code?: string };
      return json({ code: code === 'checkout_quote_changed' || code === 'checkout_quote_locked' || code === 'checkout_reconciliation_required' ? code : 'checkout_in_progress' }, 409);
    }
    if (!outcome.ok) return json({ code: 'checkout_unavailable' }, 503);
    const session = await outcome.json() as { id?: unknown; url?: unknown };
    const url = managedCheckoutUrl(session.url, session.id, mode);
    return url ? json({ id: session.id, url }, 200) : json({ code: 'checkout_unavailable' }, 503);
  } catch {
    return json({ code: 'membership_could_not_be_verified' }, 503);
  }
}
