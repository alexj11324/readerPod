import { describe, expect, it, vi } from 'vitest';
import worker, { type WorkerEnv } from '../../worker';
import { BILLING_PREVIEW_PATH } from '../../billing-preview';

const staging = 'https://readerpod-web-staging.orvilo-preview.workers.dev';
const prod = 'https://app.getreaderpod.app';
const subject = 'user_QAFixtureAccount';
const tokenFor = (sub: string) => 'Bearer fake.' + btoa(JSON.stringify({ sub }))
  .replace(/=+$/g, '').replace(/\+/g, '-').replace(/\//g, '_') + '.fixture';
const req = (o: { origin?: string; target?: string; bearer?: string; suffix?: string; method?: string } = {}) =>
  new Request((o.target ?? staging) + BILLING_PREVIEW_PATH + (o.suffix ?? ''), {
    method: o.method ?? 'POST',
    headers: { Origin: o.origin ?? staging, Authorization: o.bearer ?? tokenFor(subject) },
  });
function env(body: object = { tier: 'free', status: 'expired' }, status = 200): WorkerEnv {
  return {
    ASSETS: { fetch: vi.fn() },
    API_GATEWAY: {
      fetch: vi.fn(async () => Response.json(body, { status })),
    },
    PUBLIC_APP_ORIGIN: staging,
    RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS: subject,
  };
}

describe('Stripe-hosted membership tax sandbox', () => {
  const request = (plan = 'pro-monthly', attempt = '00000000-0000-4000-8000-000000000000', target = staging) => {
    const base = req({ target, origin: target });
    const h = new Headers(base.headers);
    h.set('X-ReaderPod-Checkout-Plan', plan);
    h.set('X-ReaderPod-Checkout-Attempt', attempt);
    return new Request(base, { headers: h });
  };
  const configured = () => ({
    ...env(),
    STRIPE_SANDBOX_RESTRICTED_KEY: 'rk_test_fixture_key',
    STRIPE_SANDBOX_PRICE_CATALOG: JSON.stringify({
      'plus-monthly': 'price_PlusMonthFixture', 'plus-yearly': 'price_PlusYearFixture',
      'pro-monthly': 'price_ProMonthFixture', 'pro-yearly': 'price_ProYearFixture',
    }),
  });
  const stripe = (changes: Record<string, unknown> = {}) => vi.fn(async () => Response.json({
    id: 'cs_test_fixture', livemode: false, automatic_tax: { enabled: true },
    url: 'https://checkout.stripe.com/c/pay/cs_test_fixture#StripeHostedData', ...changes,
  }));

  it('requires automatic tax and billing address on an existing provider price and binds the verified identity', async () => {
    const api = stripe();
    vi.stubGlobal('fetch', api);
    try {
      const result = await worker.fetch(request(), configured());
      expect(result.status).toBe(200);
      expect(result.headers.get('Cache-Control')).toBe('private, no-store');
      expect(result.headers.get('Referrer-Policy')).toBe('no-referrer');
      expect((await result.json()).url).toContain('checkout.stripe.com/c/pay/cs_test_');
      expect(api).toHaveBeenCalledWith('https://api.stripe.com/v1/checkout/sessions', expect.objectContaining({
        method: 'POST', redirect: 'error',
      }));
      const [, options] = (api.mock.calls as unknown as [string, RequestInit][])[0];
      const form = options.body as URLSearchParams;
      expect(form.get('automatic_tax[enabled]')).toBe('true');
      expect(form.get('billing_address_collection')).toBe('required');
      expect(form.get('line_items[0][price]')).toBe('price_ProMonthFixture');
      expect(form.has('line_items[0][price_data]')).toBe(false);
      expect(form.get('metadata[readerpod_app_user_id]')).toBe(subject);
      expect(form.get('subscription_data[metadata][readerpod_app_user_id]')).toBe(subject);
      expect(new Headers(options.headers).get('Idempotency-Key')).toContain(subject + ':pro-monthly:');
    } finally { vi.unstubAllGlobals(); }
  });

  it('only accepts a confirmed Managed Payments sandbox Checkout, without falling back', async () => {
    const managedEnv = { ...configured(), STRIPE_SANDBOX_CHECKOUT_TAX_MODE: 'managed_payments' as const };
    const managedUrl = 'https://checkout.stripe.com/g/pay/cs_test_fixture#StripeHostedData';
    const managed = stripe({ url: managedUrl, automatic_tax: { enabled: false }, managed_payments: { enabled: true } });
    vi.stubGlobal('fetch', managed);
    try {
      const result = await worker.fetch(request(), managedEnv);
      expect(result.status).toBe(200);
      expect((await result.json()).url).toBe(managedUrl);
      const [, options] = (managed.mock.calls as unknown as [string, RequestInit][])[0];
      const form = options.body as URLSearchParams;
      expect(form.get('managed_payments[enabled]')).toBe('true');
      expect(form.has('automatic_tax[enabled]')).toBe(false);
      expect(form.get('metadata[readerpod_app_user_id]')).toBe(subject);
      expect(form.get('subscription_data[metadata][readerpod_app_user_id]')).toBe(subject);
      expect(new Headers(options.headers).get('Idempotency-Key')).toContain('managed_payments');
    } finally { vi.unstubAllGlobals(); }
    const ordinary = stripe({ url: managedUrl, managed_payments: { enabled: false } });
    vi.stubGlobal('fetch', ordinary);
    try {
      expect((await worker.fetch(request(), managedEnv)).status).toBe(503);
      expect(ordinary).toHaveBeenCalledTimes(1);
      expect((await worker.fetch(request('pro-monthly', undefined, prod), managedEnv)).status).toBe(404);
      expect(ordinary).toHaveBeenCalledTimes(1);
    } finally { vi.unstubAllGlobals(); }
  });

  it('fails closed on a live key, unlisted price, untrusted identity and production origin', async () => {
    const api = stripe();
    vi.stubGlobal('fetch', api);
    try {
      expect((await worker.fetch(request('price_Untrusted'), configured())).status).toBe(400);
      expect((await worker.fetch(request('pro-monthly', 'not-an-attempt'), configured())).status).toBe(400);
      expect((await worker.fetch(request('pro-monthly', undefined, prod), configured())).status).toBe(404);
      expect((await worker.fetch(request(), { ...configured(), RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS: 'user_AnotherFixture' })).status).toBe(403);
      expect((await worker.fetch(request(), { ...configured(), STRIPE_SANDBOX_RESTRICTED_KEY: 'rk_live_fixture' })).status).toBe(503);
      expect(api).not.toHaveBeenCalled();
    } finally { vi.unstubAllGlobals(); }
  });


  it('rejects unsigned, cross-origin, expired identity and provider failures without creating a session', async () => {
    const api = stripe();
    vi.stubGlobal('fetch', api);
    const variant = (extra: Record<string, string>, method = 'POST') => {
      const original = request();
      const headers = new Headers(original.headers);
      for (const [key, value] of Object.entries(extra)) headers.set(key, value);
      return new Request(original.url, { headers, method });
    };
    try {
      expect((await worker.fetch(variant({ Authorization: 'Bearer invalid' }), configured())).status).toBe(401);
      expect((await worker.fetch(variant({ Origin: prod }), configured())).status).toBe(403);
      expect((await worker.fetch(variant({}, 'GET'), configured())).status).toBe(403);
      for (const [status, expected] of [[403, 401], [302, 503]]) {
        const e = { ...configured(), API_GATEWAY: env({}, status).API_GATEWAY };
        expect((await worker.fetch(request(), e)).status).toBe(expected);
      }
      for (const [tier, status] of [['plus', 'active'], ['pro', 'grace_period']]) {
        const e = { ...configured(), API_GATEWAY: env({ tier, status }).API_GATEWAY };
        expect((await worker.fetch(request(), e)).status).toBe(409);
      }
      expect(api).not.toHaveBeenCalled();
    } finally { vi.unstubAllGlobals(); }
  });

  it('does not redirect when Stripe returns missing tax, a live session, a mismatched session or a foreign URL', async () => {
    for (const change of [{ automatic_tax: { enabled: false } }, { livemode: true },
      { id: 'cs_test_different' }, { managed_payments: { enabled: true } },
      { url: 'https://checkout.stripe.com.bad.test/c/pay/cs_test_fixture' },
      { url: 'https://checkout.stripe.com/g/pay/cs_test_other' },
      { url: 'https://checkout.stripe.com/other/pay/cs_test_fixture' }]) {
      vi.stubGlobal('fetch', stripe(change));
      try { expect((await worker.fetch(request(), configured())).status).toBe(503); }
      finally { vi.unstubAllGlobals(); }
    }
  });
});
