import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createWebFunnel, landingSource } from '../lib/webFunnel';

const origin = 'https://app.getreaderpod.app';
const site = 'https://getreaderpod.app/';
const token = 'phc_synthetic';
const id = '7b83f159-432c-49eb-875c-31e9e41bf4eb';
const at = 1798164000000;

function setup(path = '/?rp_entry=home', referrer = site, now = () => at) {
  const send = vi.fn<typeof fetch>().mockResolvedValue(new Response(null, { status: 200 }));
  const funnel = createWebFunnel({
    location: new URL(path, origin),
    sessionStorage, localStorage, fetch: send,
    crypto: { randomUUID: () => id },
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
