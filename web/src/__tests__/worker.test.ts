import { describe, expect, it, vi } from 'vitest';
import worker, { type WorkerEnv } from '../../worker';
import wranglerRaw from '../../wrangler.jsonc?raw';
import stagingWranglerRaw from '../../wrangler.staging.jsonc?raw';
import headersRaw from '../../public/_headers?raw';
import robotsRaw from '../../public/robots.txt?raw';

function makeEnv(overrides: Partial<WorkerEnv> = {}): WorkerEnv {
  return {
    ASSETS: {
      fetch: vi.fn(async () =>
        new Response('<html><body>ok</body></html>', {
          status: 200,
          headers: {
            'Content-Type': 'text/html; charset=utf-8',
            'Cache-Control': 'public, max-age=3600',
          },
        }),
      ),
    },
    API_GATEWAY: {
      fetch: vi.fn(async () =>
        new Response(JSON.stringify({ ok: true }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        }),
      ),
    },
    ...overrides,
  };
}

describe('Cloudflare Worker security headers & routing', () => {
  it('enforces strict no-store, no-referrer, and frame-ancestors none on /oauth/authorize and /oauth/callback', async () => {
    for (const pathname of ['/oauth/authorize?client_id=readerpod-chromium', '/oauth/callback?code=abc']) {
      const env = makeEnv();
      const res = await worker.fetch(new Request(`https://app.getreaderpod.app${pathname}`), env);

      expect(res.status).toBe(200);
      expect(res.headers.get('X-Frame-Options')).toBe('DENY');
      expect(res.headers.get('Content-Security-Policy')).toContain("frame-ancestors 'none'");
      expect(res.headers.get('Cache-Control')).toBe('no-store');
      expect(res.headers.get('Referrer-Policy')).toBe('no-referrer');
      expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
      expect(env.API_GATEWAY.fetch).not.toHaveBeenCalled();
    }
  });

  it('applies baseline security headers to normal SPA routes', async () => {
    const env = makeEnv();
    const res = await worker.fetch(new Request('https://app.getreaderpod.app/queue'), env);

    expect(res.status).toBe(200);
    expect(res.headers.get('X-Frame-Options')).toBe('DENY');
    expect(res.headers.get('Content-Security-Policy')).toContain("frame-ancestors 'none'");
    expect(res.headers.get('Referrer-Policy')).toBe('strict-origin-when-cross-origin');
    expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff');
  });

  it('proxies /v1/* directly to API_GATEWAY and returns structured 502 on upstream failure', async () => {
    const okEnv = makeEnv();
    const okRes = await worker.fetch(new Request('https://app.getreaderpod.app/v1/library/items'), okEnv);
    expect(okRes.status).toBe(200);
    expect(okEnv.API_GATEWAY.fetch).toHaveBeenCalledTimes(1);
    expect(okEnv.ASSETS.fetch).not.toHaveBeenCalled();

    const errEnv = makeEnv({
      API_GATEWAY: {
        fetch: vi.fn(async () => {
          throw new Error('upstream down');
        }),
      },
    });
    const errSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const errRes = await worker.fetch(new Request('https://app.getreaderpod.app/v1/library/items'), errEnv);
    errSpy.mockRestore();

    expect(errRes.status).toBe(502);
    expect(errRes.headers.get('Cache-Control')).toBe('no-store');
    const body = (await errRes.json()) as { code: string };
    expect(body.code).toBe('gateway_unavailable');
  });

  it('keeps alternate production URLs disabled without disabling the staging hostname or the production custom origin', () => {
    type Config = { workers_dev?: boolean; preview_urls?: boolean; vars?: { PUBLIC_APP_ORIGIN?: string };
      services?: Array<{ binding: string; service: string }> };
    const production = JSON.parse(wranglerRaw) as Config;
    const staging = JSON.parse(stagingWranglerRaw) as Config;
    expect(production.workers_dev).toBe(false);
    expect(production.preview_urls).toBe(false);
    expect(production.vars?.PUBLIC_APP_ORIGIN).toBe('https://app.getreaderpod.app');
    expect(production.services).toContainEqual({ binding: 'API_GATEWAY', service: 'readerpod-edge-gateway' });
    expect(staging.workers_dev).toBe(true);
    expect(staging.preview_urls).toBe(false);
  });

  it('keeps /oauth/* and /v1/* in wrangler.jsonc run_worker_first and defense-in-depth public/_headers', () => {
    const wrangler = JSON.parse(wranglerRaw) as {
      assets?: { run_worker_first?: string[] };
    };
    expect(wrangler.assets?.run_worker_first).toContain('/v1/*');
    expect(wrangler.assets?.run_worker_first).toContain('/oauth/*');

    expect(headersRaw).toContain('/oauth/*');
    expect(headersRaw).toContain('Cache-Control: no-store');
    expect(headersRaw).toContain('Referrer-Policy: no-referrer');
    expect(headersRaw).toContain('X-Frame-Options: DENY');

    const staging = JSON.parse(stagingWranglerRaw) as {
      name?: string;
      assets?: { run_worker_first?: string[] };
      services?: Array<{ binding: string; service: string }>;
      vars?: { PUBLIC_APP_ORIGIN?: string };
    };
    expect(staging.name).toBe('readerpod-web-staging');
    expect(staging.assets?.run_worker_first).toEqual(['/v1/*', '/oauth/*', '/billing/sandbox-checkout']);
    expect(staging.services).toContainEqual({
      binding: 'API_GATEWAY',
      service: 'readerpod-staging',
    });
    expect(staging.vars?.PUBLIC_APP_ORIGIN).toBe(
      'https://readerpod-web-staging.orvilo-preview.workers.dev',
    );
  });

  it('ships static public/robots.txt and plain-text headers so app.getreaderpod.app does not serve SPA HTML for /robots.txt', () => {
    expect(robotsRaw).toMatch(/^User-agent:\s*\*/m);
    expect(robotsRaw).toMatch(/^Disallow:\s*\//m);
    expect(headersRaw).toContain('/robots.txt');
    expect(headersRaw).toContain('Content-Type: text/plain; charset=utf-8');
  });
});
