const PREFERENCE = 'readerpod:web-funnel:consent-v1';
const VISIT = 'readerpod:web-funnel:visit-v1';
const APP_ORIGIN = 'https://app.getreaderpod.app';
const SITE_ORIGIN = 'https://getreaderpod.app';
const INGEST = 'https://us.i.posthog.com/i/v0/e/';
const MAX_VISIT_MS = 30 * 60 * 1000;

type Source = 'website_home' | 'other';
type Step = 'web_app_landed' | 'web_account_activated';
type Visit = { consent: string; id: string; at: number; source: Source; landed: boolean; activated: boolean };

export function landingSource(url: URL, referrer: string): Source {
  if (url.pathname !== '/' || url.searchParams.get('rp_entry') !== 'home') return 'other';
  try {
    return new URL(referrer).origin === SITE_ORIGIN ? 'website_home' : 'other';
  } catch {
    return 'other';
  }
}

type Browser = Pick<Window, 'localStorage' | 'sessionStorage' | 'fetch'> & {
  location: Pick<Location, 'origin' | 'href'>;
  crypto: Pick<Crypto, 'randomUUID'>;
};

export function createWebFunnel(browser: Browser, token: string, reference: string, now = Date.now) {
  const enabled = browser.location.origin === APP_ORIGIN && /^phc_[A-Za-z0-9_]+$/.test(token);
  const initial = new URL(browser.location.href);
  const eligible = ['/', '/sign-in', '/queue'].includes(initial.pathname);
  const canSetConsent = !initial.pathname.startsWith('/oauth/') && initial.pathname !== '/oauth';
  const initialSource = landingSource(initial, reference);

  function consentGrant(): string | null {
    try {
      const value = enabled ? browser.localStorage.getItem(PREFERENCE) : null;
      return value && /^yes:[a-f0-9-]{36}$/.test(value) ? value : null;
    } catch {
      return null;
    }
  }

  function consented(): boolean {
    return consentGrant() !== null;
  }

  function setConsent(allowed: boolean): boolean {
    if (!enabled || !canSetConsent) return false;
    try {
      if (allowed) {
        if (!consentGrant()) browser.localStorage.setItem(PREFERENCE, 'yes:' + browser.crypto.randomUUID());
      } else {
        browser.localStorage.setItem(PREFERENCE, 'no');
        browser.sessionStorage.removeItem(VISIT);
      }
      return allowed;
    } catch {
      return false;
    }
  }

  function visit(consent: string): Visit | null {
    const ts = now();
    const saved: unknown = JSON.parse(browser.sessionStorage.getItem(VISIT) || 'null');
    if (saved && typeof saved === 'object') {
      const p = saved as Partial<Visit>;
      if (
        p.consent === consent &&
        typeof p.id === 'string' &&
        /^[a-f0-9-]{36}$/.test(p.id) &&
        typeof p.at === 'number' &&
        ts >= p.at && ts - p.at < MAX_VISIT_MS &&
        (p.source === 'website_home' || p.source === 'other') &&
        typeof p.landed === 'boolean' && typeof p.activated === 'boolean'
      ) {
        // Leave a prior direct arrival alone, but start a distinct visit after
        // a confirmed homepage navigation. Page reloads still reuse the visit.
        if (initialSource !== 'website_home' || p.source === 'website_home') return p as Visit;
      }
    }
    if (!eligible) return null;
    return { consent, id: browser.crypto.randomUUID(), at: ts, source: initialSource, landed: false, activated: false };
  }

  function record(event: Step): void {
    const consent = consentGrant();
    if (!consent || !eligible) return;
    try {
      const current = visit(consent);
      if (!current) return;
      if (event === 'web_app_landed') {
        if (current.landed) return;
        current.landed = true;
      } else {
        if (!current.landed || current.activated) return;
        current.activated = true;
      }
      if (consentGrant() !== consent) return;
      browser.sessionStorage.setItem(VISIT, JSON.stringify(current));
      // No browser SDK, autocapture, session replay, IDs from Clerk or URL/referrer strings.
      // Receipt loss is preferable to blocking reading or recording a duplicate.
      void browser.fetch(INGEST, {
        method: 'POST',
        credentials: 'omit',
        referrerPolicy: 'no-referrer',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          api_key: token,
          event,
          distinct_id: current.id,
          properties: {
            platform: 'web',
            entry: current.source,
            $process_person_profile: false,
            $geoip_disable: true,
          },
        }),
        keepalive: true,
      }).catch(() => {});
    } catch {
      // Restricted storage or unavailable telemetry never blocks auth or the library.
    }
  }

  return { enabled: enabled && canSetConsent, consented, setConsent, record };
}

let client: ReturnType<typeof createWebFunnel> | undefined;
export function webFunnel() {
  client ??= createWebFunnel(window, (import.meta.env.VITE_POSTHOG_PROJECT_TOKEN || '').trim(), document.referrer);
  return client;
}
