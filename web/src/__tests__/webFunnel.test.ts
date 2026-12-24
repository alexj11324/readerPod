import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createWebFunnel, landingSource } from '../lib/webFunnel';

const origin = 'https://app.getreaderpod.app';
const site = 'https://getreaderpod.app/';
const token = 'phc_synthetic';
const id = '7b83f159-432c-49eb-875c-31e9e41bf4eb';
const at = 1798164000000;
const arrivedId = '117a515d-571a-4a13-8295-8a51216c0730';

function setup(path = '/?rp_entry=home', referrer = site, now = () => at, visitId: ReturnType<Crypto['randomUUID']> = id) {
  const send = vi.fn<typeof fetch>().mockResolvedValue(new Response(null, { status: 200 }));
  const funnel = createWebFunnel({
    location: new URL(path, origin),
    sessionStorage, localStorage, fetch: send,
    crypto: { randomUUID: () => visitId },
  }, token, referrer, now);
  return { funnel, send };
}

describe('optional Web acquisition funnel', () => {
  beforeEach(() => {
    localStorage.clear();
    sessionStorage.clear();
  });

  it('does not store a pseudonym or send anything before Web consent', () => {
    const { funnel, send } = setup();
    funnel.record('web_app_landed');
    funnel.record('web_account_activated');
    expect(sessionStorage.length).toBe(0);
    expect(localStorage.length).toBe(0);
    expect(send).not.toHaveBeenCalled();
  });

  it('uses one ID per consented visit, dedupes mounts/activation, and sends only an explicit envelope', () => {
    const { funnel, send } = setup('/?rp_entry=home&email=user@example.com#skipped');
    expect(funnel.setConsent(true)).toBe(true);
    funnel.record('web_app_landed');
    funnel.record('web_app_landed');
    const afterRedirect = setup('/queue');
    afterRedirect.funnel.record('web_app_landed');
    afterRedirect.funnel.record('web_account_activated');
    afterRedirect.funnel.record('web_account_activated');
    expect(send).toHaveBeenCalledOnce();
    expect(afterRedirect.send).toHaveBeenCalledOnce();
    const payloads = [send.mock.calls[0], afterRedirect.send.mock.calls[0]];
    payloads.forEach(([path, options], index) => {
      expect(path).toBe('https://us.i.posthog.com/i/v0/e/');
      expect(options?.credentials).toBe('omit');
      expect(options?.referrerPolicy).toBe('no-referrer');
      expect(JSON.parse(String(options?.body))).toEqual({
        api_key: token, distinct_id: id,
        event: index === 0 ? 'web_app_landed' : 'web_account_activated',
        properties: { platform: 'web', entry: 'website_home', $process_person_profile: false, $geoip_disable: true },
      });
    });
  });

  it('starts a newly attributed visit after a direct visit returns via the real homepage CTA', () => {
    const direct = setup('/', '');
    direct.funnel.setConsent(true);
    direct.funnel.record('web_app_landed');
    expect(JSON.parse(String(direct.send.mock.calls[0]?.[1]?.body))).toMatchObject({
      distinct_id: id, properties: { entry: 'other' },
    });

    const forged = setup('/?rp_entry=home', 'https://getreaderpod.app.invalid/');
    forged.funnel.record('web_app_landed');
    expect(forged.send).not.toHaveBeenCalled();
    const unverified = setup('/?rp_entry=home', '');
    unverified.funnel.record('web_app_landed');
    expect(unverified.send).not.toHaveBeenCalled();

    const arrived = setup('/?rp_entry=home', site, () => at + 1, arrivedId);
    arrived.funnel.record('web_app_landed');
    expect(JSON.parse(String(arrived.send.mock.calls[0]?.[1]?.body))).toMatchObject({
      distinct_id: arrivedId, properties: { entry: 'website_home' },
    });
    const reload = setup('/?rp_entry=home', site, () => at + 2);
    reload.funnel.record('web_app_landed');
    expect(reload.send).not.toHaveBeenCalled();

    const signedIn = setup('/queue', '', () => at + 3);
    signedIn.funnel.record('web_account_activated');
    expect(JSON.parse(String(signedIn.send.mock.calls[0]?.[1]?.body))).toMatchObject({
      distinct_id: arrivedId, properties: { entry: 'website_home' },
    });
  });

  it('does not reuse an old tab visit after a different tab revokes and regrants consent', () => {
    const earlier = setup();
    earlier.funnel.setConsent(true);
    earlier.funnel.record('web_app_landed');
    const otherTabStorage = { getItem: () => null, setItem: vi.fn(), removeItem: vi.fn() };
    const otherTab = createWebFunnel({
      location: new URL('/', origin), localStorage,
      sessionStorage: otherTabStorage as unknown as Storage,
      fetch: vi.fn<typeof fetch>(), crypto: { randomUUID: () => arrivedId },
    }, token, '');
    otherTab.setConsent(false);
    expect(earlier.funnel.consented()).toBe(false);
    otherTab.setConsent(true);
    expect(earlier.funnel.consented()).toBe(true);
    earlier.funnel.record('web_account_activated');
    expect(earlier.send).toHaveBeenCalledOnce();
    const current = setup('/queue', '', () => at + 1, arrivedId);
    current.funnel.record('web_app_landed');
    const payload = JSON.parse(String(current.send.mock.calls[0]?.[1]?.body));
    expect(payload).toMatchObject({ distinct_id: arrivedId, event: 'web_app_landed' });
    expect(payload.properties).not.toHaveProperty('consent');
  });

  it('honors opt-out, clears the temporary visit, and skips OAuth and non-production', () => {
    const { funnel, send } = setup();
    expect(funnel.setConsent(true)).toBe(true);
    funnel.record('web_app_landed');
    expect(funnel.setConsent(false)).toBe(false);
    funnel.record('web_account_activated');
    expect(sessionStorage.length).toBe(0);
    expect(send).toHaveBeenCalledOnce();
    const oauth = setup('/oauth/callback?secret=not-captured');
    expect(oauth.funnel.enabled).toBe(false);
    oauth.funnel.record('web_app_landed');
    expect(oauth.send).not.toHaveBeenCalled();
    const staging = setup('https://staging.example/?rp_entry=home');
    expect(staging.funnel.enabled).toBe(false);
    expect(staging.funnel.setConsent(true)).toBe(false);
  });

  it('does not trust lookalike or absent referrers, arbitrary source names, or non-root pages', () => {
    for (const [url, ref] of [
      [origin + '/?rp_entry=home', 'https://getreaderpod.app.invalid/'],
      [origin + '/?rp_entry=home', ''],
      [origin + '/?rp_entry=private-data', site],
      [origin + '/sign-in?rp_entry=home', site],
    ]) expect(landingSource(new URL(url), ref)).toBe('other');
  });

  it('does not join an account activation to an expired visit', () => {
    const { funnel } = setup();
    funnel.setConsent(true);
    funnel.record('web_app_landed');
    const later = setup('/queue', '', () => at + 30 * 60 * 1000);
    later.funnel.record('web_account_activated');
    expect(later.send).not.toHaveBeenCalled();
  });
});
