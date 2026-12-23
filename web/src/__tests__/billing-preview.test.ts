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
    RC_SANDBOX_WEB_PURCHASE_LINK: 'https://pay.rev.cat/fixtureTokenOnly',
    RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS: subject,
  };
}

describe('private membership sandbox route', () => {
  it('returns a shortest-lived non-cacheable link for the same gateway-verified and allowlisted identity', async () => {
    const e = env();
    const response = await worker.fetch(req(), e);
    expect(response.status).toBe(200);
    expect(response.headers.get('Cache-Control')).toBe('private, no-store');
    expect(response.headers.get('Referrer-Policy')).toBe('no-referrer');
    expect(await response.json()).toEqual({ url: 'https://pay.rev.cat/fixtureTokenOnly/' + subject });
    const call = vi.mocked(e.API_GATEWAY.fetch).mock.calls[0]?.[0];
    expect(call?.url).toBe(staging + '/v1/sync/entitlements/me');
    expect(call?.headers.get('Authorization')).toBe(tokenFor(subject));
  });

  it('never serves sandbox checkout from production, without a secret, or with the wrong destination', async () => {
    const e = env();
    expect((await worker.fetch(req({ target: prod }), e)).status).toBe(404);
    for (const link of [undefined, 'https://pay.rev.cat.evil.test/fixtureTokenOnly', 'https://pay.rev.cat/fixtureTokenOnly?x=y', 'https://pay.rev.cat/fixtureTokenOnly/another']) {
      expect((await worker.fetch(req(), { ...e, RC_SANDBOX_WEB_PURCHASE_LINK: link })).status).toBe(404);
    }
    expect(e.API_GATEWAY.fetch).not.toHaveBeenCalled();
  });

  it('rejects unauthenticated, cross-site, unlisted, and unverified accounts', async () => {
    expect((await worker.fetch(req({ bearer: 'Bearer broken' }), env())).status).toBe(401);
    expect((await worker.fetch(req({ origin: prod }), env())).status).toBe(403);
    expect((await worker.fetch(req({ suffix: '?user=somebody' }), env())).status).toBe(403);
    expect((await worker.fetch(req({ method: 'GET' }), env())).status).toBe(403);
    expect((await worker.fetch(req({ bearer: tokenFor('user_OtherFixture') }), env())).status).toBe(403);
    expect((await worker.fetch(req(), env({}, 403))).status).toBe(401);
    expect((await worker.fetch(req(), env({}, 302))).status).toBe(503);
    expect((await worker.fetch(req(), env({ tier: 'free', status: 'unknown' }))).status).toBe(503);
  });

  it('does not start a second checkout for an active or grace-period paid membership', async () => {
    for (const [tier, status] of [['plus', 'active'], ['pro', 'grace_period']]) {
      const response = await worker.fetch(req(), env({ tier, status }));
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({ code: 'existing_membership' });
    }
    expect((await worker.fetch(req(), env({ tier: 'pro', status: 'expired' }))).status).toBe(200);
  });
});
