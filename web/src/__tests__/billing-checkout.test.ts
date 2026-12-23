// @vitest-environment node
import { afterEach, describe, expect, it, vi } from 'vitest';
import worker, { type WorkerEnv } from '../../worker';
import { CheckoutSlot } from '../../checkout-slot';
import { BILLING_ORIGINS, BILLING_PATHS, stripePlans, type BillingMode } from '../../checkout-contract';

const subject = 'user_QAFixtureAccount';
const catalog = Object.fromEntries(stripePlans.map((plan, index) => [plan, 'price_Fixture00000' + index]));
// Independently precomputed SHA-256 values for the fixture Stripe quotes.
// The tests never ask the production quote builder to make the browser input.
const revisions: Record<BillingMode, Record<string,string>> = {
  "live": {
    "plus-monthly:0": "90e7268c5b59941535118c4854c5693bd73e6ef2d8861fa4abed5473b5d20f65",
    "plus-yearly:0": "52392113d2d026040b209e5411ba92b9260fe4cfa4c884a71ed5c7fb6835f54c",
    "pro-monthly:0": "e0677c47e84cd779f33abb1a6c7b9608d222084c99d37d4fdc5951770d5d592a",
    "pro-yearly:0": "ab92f3dc860fdb2c1a0b87a6a7a6f3337f2735e6b0a428029185ea99a38167b8"
  },
  "sandbox": {
    "plus-monthly:0": "a2f09b0114858df4aaf6490404a80f0b1db7c37f1248591c787666ff517e0d19",
    "plus-yearly:0": "bf63499024e84c3955d2b1a59140fb65a345583074c540e8b16882c96b6635f0",
    "pro-monthly:0": "35a245caca06355fec1d64ac584787c70d7df5258d84c5a322c5a7c49a9e618b",
    "pro-monthly:100": "9578268570840a28c63c62619e55cb035e638be3bd85e8f835766ed7f8df8ac8",
    "pro-monthly:200": "4c43d4705b555b83efac85e382325266eeebfaf057778a5f4ca10c3e3a4b5b54",
    "pro-yearly:0": "c6f40e4b0e6886b547afdfdc9280cbe1e6b2c926a03a1e1bb5541a12f1d4d049"
  }
};
function revision(mode: BillingMode, plan: string, adjustment = 0) {
  return revisions[mode][plan + ':' + adjustment] ?? '0'.repeat(64);
}
const request = (mode: BillingMode = 'sandbox', opts: { method?: string; origin?: string; plan?: string; suffix?: string; quote?: string } = {}) => new Request(
  BILLING_ORIGINS[mode] + BILLING_PATHS[mode] + (opts.suffix ?? ''), {
    method: opts.method ?? 'POST',
    headers: {
      Authorization: 'Bearer fixture.signed.token',
      Origin: opts.origin ?? BILLING_ORIGINS[mode],
      'X-ReaderPod-Checkout-Plan': opts.plan ?? 'pro-monthly',
      'X-ReaderPod-Checkout-Quote': opts.quote ?? revision(mode, opts.plan ?? 'pro-monthly'),
      'X-ReaderPod-Membership': 'forged',
    },
  },
);
function fixtures(mode: BillingMode = 'sandbox', changes: Record<string, unknown> = {}) {
  const live = mode === 'live';
  const store = new Map<string, unknown>();
  const state = { storage: {
    async get<T>(key: string) { return store.get(key) as T | undefined; },
    async put<T>(key: string, value: T) { store.set(key, value); },
    async delete(key: string) { return store.delete(key); },
  } };
  const api = vi.fn(async () => Response.json({
    subject, environment: live ? 'production' : 'sandbox', tier: 'free', status: 'expired', ...changes,
  }));
  const env: WorkerEnv = {
    ASSETS: { fetch: vi.fn() }, API_GATEWAY: { fetch: api },
    PUBLIC_APP_ORIGIN: BILLING_ORIGINS[mode], RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS: subject,
    ...(live ? {
      STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED: 'true',
      STRIPE_LIVE_RESTRICTED_KEY: 'rk_live_fixture',
      STRIPE_LIVE_PRICE_CATALOG: JSON.stringify(catalog),
    } : {
      STRIPE_SANDBOX_RESTRICTED_KEY: 'rk_test_fixture',
      STRIPE_SANDBOX_PRICE_CATALOG: JSON.stringify(catalog),
    }),
  };
  let slot = new CheckoutSlot(state, env);
  const slotName = vi.fn((name: string) => name);
  env.BILLING_CHECKOUT_SLOTS = { idFromName: slotName, get: () => slot };
  return { env, api, slotName, resetInMemory: () => { slot = new CheckoutSlot(state, env); } };
}
// Sanitized initial Stripe Managed Payments Checkout response observed in
// ReaderPod staging on #1015 (before address inputs and successful payment).
const stripeOwnedTax = {
  enabled: true, provider: 'stripe', liability: { type: 'stripe' },
  status: 'requires_location_inputs',
};

function stripe(mode: BillingMode = 'sandbox', changes: Record<string, unknown> = {}) {
  let createFailure: Response | undefined;
  let quoteAdjustment = 0;
  let currentSession: Record<string, unknown> = {};
  let currentSubscription: Record<string, unknown> = {};
  const live = mode === 'live';
  let num = 0;
  const creates: RequestInit[] = [];
  const api = vi.fn(async (input: string, init: RequestInit) => {
    const url = new URL(input);
    expect(url.origin).toBe('https://api.stripe.com');
    expect(new Headers(init.headers).get('Authorization')).toBe(live ? 'Bearer rk_live_fixture' : 'Bearer rk_test_fixture');
    const resource = url.pathname.split('/').at(-1)!;
    const created = 'cs_' + (live ? 'live' : 'test') + '_fixture' + (num + 1);
    const session = {
      id: created, url: 'https://checkout.stripe.com/g/pay/' + created + '#StripeHostedData',
      livemode: live, mode: 'subscription', status: 'open', automatic_tax: { enabled: false },
      managed_payments: { enabled: true }, metadata: { readerpod_app_user_id: subject }, ...changes,
    };
    if (resource.startsWith('price_')) {
      return Response.json({
        id: resource, livemode: live, active: true, type: 'recurring', currency: 'usd',
        unit_amount: 1000 + Object.values(catalog).indexOf(resource) + quoteAdjustment,
        recurring: { interval: /[13]$/.test(resource) ? 'year' : 'month', interval_count: 1, usage_type: 'licensed' },
      });
    }
    if (resource === 'sessions') {
      if (init.method === 'GET') return Response.json({ data: currentSession.id ? [currentSession] : [] });
      creates.push(init);
      if (createFailure) {
        const failure = createFailure;
        createFailure = undefined;
        return failure;
      }
      num += 1;
      const form = init.body as URLSearchParams;
      currentSession = { ...session, client_reference_id: form.get('client_reference_id'), ...changes };
      return Response.json(currentSession);
    }
    if (resource.startsWith('cs_')) return Response.json(currentSession);
    if (resource.startsWith('sub_')) return Response.json(currentSubscription);
    return new Response(null, { status: 404 });
  });
  vi.stubGlobal('fetch', api);
  return {
    api, creates, failCreate: (response: Response) => { createFailure = response; },
    adjustQuote: (amount: number) => { quoteAdjustment = amount; },
    session: (patch: Record<string, unknown>) => { currentSession = { ...currentSession, ...patch }; },
    subscription: (patch: Record<string, unknown>) => {
      currentSubscription = { id: 'sub_fixture', livemode: live, metadata: { readerpod_app_user_id: subject }, ...patch };
    },
  };
}
afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); });

describe('ReaderPod billing worker and durable checkout slot', () => {
  it('exposes only provider amounts and creates a confirmed Managed session bound to the Gateway subject', async () => {
    const { env, api, slotName } = fixtures();
    const provider = stripe();
    const catalogView = await worker.fetch(request('sandbox', { method: 'GET' }), env);
    expect(await catalogView.json()).toEqual({
      tier: 'free', status: 'expired',
      plans: stripePlans.map((plan, index) => ({ plan, amount: 1000 + index, currency: 'usd', revision: revision('sandbox', plan) })),
    });
    const result = await worker.fetch(request(), env);
    expect(result.status).toBe(200);
    expect(result.headers.get('Cache-Control')).toBe('private, no-store');
    expect(result.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(await result.json()).toEqual({
      id: 'cs_test_fixture1', url: 'https://checkout.stripe.com/g/pay/cs_test_fixture1#StripeHostedData',
    });
    const auth = (api.mock.calls as unknown as [Request][])[0][0].headers;
    expect(auth.get('X-ReaderPod-Billing-Admission')).toBe('v1');
    expect(auth.get('X-ReaderPod-Membership')).toBeNull();
    expect(slotName).toHaveBeenCalledWith(subject);
    expect(provider.creates).toHaveLength(1);
    const options = provider.creates[0];
    expect(options.redirect).toBe('manual');
    const form = options.body as URLSearchParams;
    expect(form.get('managed_payments[enabled]')).toBe('true');
    expect(form.has('automatic_tax[enabled]')).toBe(false);
    expect(form.get('line_items[0][price]')).toBe(catalog['pro-monthly']);
    expect(form.has('line_items[0][price_data]')).toBe(false);
    expect(form.get('metadata[readerpod_app_user_id]')).toBe(subject);
    expect(form.get('subscription_data[metadata][readerpod_app_user_id]')).toBe(subject);
    expect(form.get('success_url')).toBe(BILLING_ORIGINS.sandbox + '/membership?result=submitted');
    expect(new Headers(options.headers).get('Idempotency-Key')).not.toContain(subject);
    expect(new Headers(options.headers).get('Idempotency-Key')).toContain(form.get('client_reference_id'));
  });

  it('does not open publicly by default, uses only its own environment key, and uses the exact live route when activated', async () => {
    const { env } = fixtures('live');
    const provider = stripe('live');
    expect((await worker.fetch(request('live'), { ...env, STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED: 'false' })).status).toBe(404);
    expect((await worker.fetch(request('sandbox'), env)).status).toBe(404);
    expect((await worker.fetch(request('live'), { ...env, STRIPE_LIVE_RESTRICTED_KEY: 'rk_test_fixture' })).status).toBe(503);
    expect(provider.api).not.toHaveBeenCalled();
    const result = await worker.fetch(request('live'), env);
    expect(result.status).toBe(200);
    expect((await result.json()).id).toBe('cs_live_fixture1');
  });

  it('fails before Stripe for cross-origin, foreign/legacy authority, an active Apple account and untrusted prices', async () => {
    const { env } = fixtures();
    const provider = stripe();
    expect((await worker.fetch(request('sandbox', { origin: BILLING_ORIGINS.live }), env)).status).toBe(403);
    expect((await worker.fetch(request('sandbox', { plan: 'price_Untrusted' }), env)).status).toBe(400);
    expect((await worker.fetch(request('sandbox', { suffix: '?result=submitted' }), env)).status).toBe(403);
    for (const [change, status] of [
      [{ environment: 'production' }, 503],
      [{ subject: undefined }, 503],
      [{ subject: 'user_AnotherFixture' }, 403],
      [{ tier: 'plus', status: 'grace_period' }, 409],
    ] as const) {
      expect((await worker.fetch(request(), fixtures('sandbox', change).env)).status).toBe(status);
    }
    const unsigned = new Request(request(), { headers: { Origin: BILLING_ORIGINS.sandbox, 'X-ReaderPod-Checkout-Plan': 'plus-monthly', 'X-ReaderPod-Checkout-Quote': revision('sandbox', 'plus-monthly') } });
    expect((await worker.fetch(unsigned, env)).status).toBe(401);
    expect(provider.api).not.toHaveBeenCalled();
  });

  it('never redirects or falls back for unconfirmed Managed Payments, cross-account, mode-mismatched and unsafe Stripe responses', async () => {
    for (const patch of [
      { managed_payments: undefined }, { managed_payments: { enabled: false } },
      { managed_payments: undefined, automatic_tax: stripeOwnedTax },
      { automatic_tax: { enabled: true } },
      { automatic_tax: { ...stripeOwnedTax, provider: 'other' } },
      { automatic_tax: { ...stripeOwnedTax, liability: { type: 'self' } } },
      { automatic_tax: { ...stripeOwnedTax, liability: { type: 'account', account: 'acct_fixture' } } },
      { automatic_tax: { ...stripeOwnedTax, liability: { type: 'stripe', account: 'acct_fixture' } } },
      { automatic_tax: { enabled: false, liability: { type: 'self' } } },
      { livemode: true }, { metadata: { readerpod_app_user_id: 'user_Different' } },
      { status: 'complete' }, { url: 'https://checkout.stripe.com/g/pay/cs_test_other' },
      { url: 'https://checkout.stripe.com.evil.example/g/pay/cs_test_fixture1' },
    ]) {
      const { env } = fixtures();
      const provider = stripe('sandbox', patch);
      expect((await worker.fetch(request(), env)).status).toBe(503);
      expect(provider.creates).toHaveLength(1);
    }
  });

  it('does not follow redirect responses from the Stripe API with the restricted key', async () => {
    const { env } = fixtures();
    const provider = stripe();
    provider.failCreate(new Response(null, { status: 302, headers: { Location: 'https://not-stripe.example/' } }));
    expect((await worker.fetch(request(), env)).status).toBe(503);
    expect(provider.api).toHaveBeenCalledTimes(2); // one price and one create, no follow
    expect(provider.creates[0].redirect).toBe('manual');
  });

  it('creates and reopens one Stripe-owned tax checkout, blocks overlapping or pending sessions, then verifies terminal state', async () => {
    const { env, resetInMemory } = fixtures();
    const provider = stripe('sandbox', { automatic_tax: stripeOwnedTax, payment_status: 'unpaid' });
    const [one, two] = await Promise.all([worker.fetch(request(), env), worker.fetch(request(), env)]);
    const first = await one.json();
    expect(first).toEqual({ id: 'cs_test_fixture1', url: 'https://checkout.stripe.com/g/pay/cs_test_fixture1#StripeHostedData' });
    expect(await two.json()).toEqual(first);
    expect((provider.creates[0].body as URLSearchParams).has('automatic_tax[enabled]')).toBe(false);
    expect(provider.creates).toHaveLength(1);
    resetInMemory();
    expect((await worker.fetch(request('sandbox', { plan: 'plus-monthly' }), env)).status).toBe(409);
    expect(provider.creates).toHaveLength(1);
    provider.session({ status: 'complete', subscription: 'sub_fixture', payment_status: 'unpaid' });
    provider.subscription({ status: 'incomplete' });
    expect((await worker.fetch(request(), env)).status).toBe(409);
    provider.subscription({ status: 'active' });
    expect((await worker.fetch(request(), env)).status).toBe(409);
    provider.subscription({ status: 'canceled' });
    expect((await worker.fetch(request(), env)).status).toBe(200);
    expect(provider.creates).toHaveLength(2);
  });

  it('does not mint a different provider key after a lost create response and process restart', async () => {
    const { env, resetInMemory } = fixtures();
    const first = stripe('sandbox', { managed_payments: { enabled: false } });
    expect((await worker.fetch(request(), env)).status).toBe(503);
    resetInMemory();
    const second = stripe();
    expect((await worker.fetch(request(), env)).status).toBe(200);
    const key = (init: RequestInit) => new Headers(init.headers).get('Idempotency-Key');
    expect(key(second.creates[0])).toBe(key(first.creates[0]));
    expect(String(second.creates[0].body)).toBe(String(first.creates[0].body));
  });

  it('revalidates displayed quote without letting the browser select a provider Price', async () => {
    const { env } = fixtures();
    const provider = stripe();
    provider.adjustQuote(100);
    expect((await worker.fetch(request(), env)).status).toBe(409);
    expect(provider.creates).toHaveLength(0);
    const fresh = request('sandbox', { quote: revision('sandbox', 'pro-monthly', 100) });
    expect((await worker.fetch(fresh, env)).status).toBe(200);
    expect(provider.creates).toHaveLength(1);
    expect((provider.creates[0].body as URLSearchParams).get('line_items[0][price]')).toBe(catalog['pro-monthly']);
    expect((await worker.fetch(request(), env)).status).toBe(409);
    provider.adjustQuote(200);
    const latest = request('sandbox', { quote: revision('sandbox', 'pro-monthly', 200) });
    const drift = await worker.fetch(latest, env);
    expect(drift.status).toBe(409);
    expect(await drift.json()).toEqual({ code: 'checkout_quote_locked' });
    expect((await worker.fetch(request('sandbox', { quote: revision('sandbox', 'pro-monthly', 100) }), env)).status).toBe(409);
    expect(provider.creates).toHaveLength(1);
  });

  it('opens another attempt only when the first provider response proves input validation rejected creation', async () => {
    const { env } = fixtures();
    const provider = stripe();
    provider.failCreate(Response.json({ error: { type: 'invalid_request_error', code: 'parameter_unknown',
      param: 'managed_payments[enabled]' } }, { status: 400, headers: { 'Request-Id': 'req_validation' } }));
    expect((await worker.fetch(request(), env)).status).toBe(503);
    expect((await worker.fetch(request('sandbox', { plan: 'plus-monthly' }), env)).status).toBe(200);
    expect(new Headers(provider.creates[0].headers).get('Idempotency-Key'))
      .not.toBe(new Headers(provider.creates[1].headers).get('Idempotency-Key'));
  });

  it('keeps an ambiguous hold even if a later response reports validation rejection, and never clears it by time or absence', async () => {
    const { env } = fixtures();
    const provider = stripe();
    const clock = vi.spyOn(Date, 'now');
    const start = 1800000000000;
    clock.mockReturnValue(start);
    provider.failCreate(Response.json({ error: { type: 'api_error' } }, { status: 500 }));
    expect((await worker.fetch(request(), env)).status).toBe(503);
    provider.failCreate(Response.json({ error: { type: 'invalid_request_error', code: 'parameter_invalid_integer',
      param: 'expires_at' } }, { status: 400, headers: { 'Request-Id': 'req_validation' } }));
    expect((await worker.fetch(request(), env)).status).toBe(503);
    clock.mockReturnValue(start + 26 * 60 * 60 * 1000);
    const response = await worker.fetch(request('sandbox', { plan: 'plus-monthly' }), env);
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ code: 'checkout_reconciliation_required' });
    expect(provider.creates).toHaveLength(2);
  });

  it('recovers a positively matched late session without another create, then starts fresh after verified expiration', async () => {
    const { env, resetInMemory } = fixtures();
    const provider = stripe('sandbox', { url: 'https://untrusted.example/checkout', automatic_tax: stripeOwnedTax });
    const clock = vi.spyOn(Date, 'now');
    const start = 1800000000000;
    clock.mockReturnValue(start);
    expect((await worker.fetch(request(), env)).status).toBe(503);
    clock.mockReturnValue(start + 7 * 60 * 1000);
    provider.session({ url: 'https://checkout.stripe.com/g/pay/cs_test_fixture1' });
    const recovered = await worker.fetch(request(), env);
    expect(recovered.status).toBe(200);
    expect((await recovered.json()).id).toBe('cs_test_fixture1');
    expect(provider.creates).toHaveLength(1);
    resetInMemory();
    provider.session({ status: 'expired', url: null });
    expect((await worker.fetch(request(), env)).status).toBe(503); // second mocked create also has bad hosted URL
    expect(provider.creates).toHaveLength(2);
  });


  it('does not recover or reopen a matched Stripe session if Stripe owns neither the tax nor the managed sale', async () => {
    const { env } = fixtures();
    const provider = stripe('sandbox', { managed_payments: undefined, automatic_tax: stripeOwnedTax });
    const clock = vi.spyOn(Date, 'now');
    const start = 1800000000000;
    clock.mockReturnValue(start);
    expect((await worker.fetch(request(), env)).status).toBe(503);
    clock.mockReturnValue(start + 7 * 60 * 1000);
    expect((await worker.fetch(request(), env)).status).toBe(409);
    provider.session({ managed_payments: { enabled: true }, automatic_tax: stripeOwnedTax });
    expect((await worker.fetch(request(), env)).status).toBe(200);
    provider.session({ automatic_tax: { ...stripeOwnedTax, liability: { type: 'self' } } });
    const blocked = await worker.fetch(request(), env);
    expect(blocked.status).toBe(409);
    expect(await blocked.json()).toEqual({ code: 'checkout_in_progress' });
    expect(provider.creates).toHaveLength(1);
  });

});
