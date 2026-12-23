/**
 * ReaderPod Web App Cloudflare Worker (app.getreaderpod.app).
 *
 * - Proxies `/v1/*` same-origin to `readerpod-edge-gateway` via Service Binding
 *   (`env.API_GATEWAY`) with zero CORS overhead and streaming pass-through.
 * - Runs first on `/oauth/*` to guarantee clickjacking, referrer, and no-store
 *   security headers on `/oauth/authorize` and `/oauth/callback`.
 * - Serves static SPA assets from `./dist` via Cloudflare Workers Static Assets
 *   (`env.ASSETS`) with defense-in-depth security headers.
 */

import { billingCheckout } from './billing-checkout';
import { BILLING_PATHS } from './checkout-contract';
export { CheckoutSlot } from './checkout-slot';

export interface WorkerAssetFetcher {
  fetch(request: Request): Promise<Response>;
}

export interface WorkerEnv {
  ASSETS: WorkerAssetFetcher;
  API_GATEWAY: WorkerAssetFetcher;
  PUBLIC_APP_ORIGIN?: string;
  RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS?: string;
  STRIPE_SANDBOX_RESTRICTED_KEY?: string;
  STRIPE_SANDBOX_PRICE_CATALOG?: string;
  STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED?: string;
  STRIPE_LIVE_RESTRICTED_KEY?: string;
  STRIPE_LIVE_PRICE_CATALOG?: string;
  BILLING_CHECKOUT_SLOTS?: {
    idFromName(name: string): unknown;
    get(id: unknown): WorkerAssetFetcher;
  };
}

const SPA_SECURITY_HEADERS: Record<string, string> = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'X-Frame-Options': 'DENY',
  'Content-Security-Policy': "frame-ancestors 'none'",
  'Permissions-Policy': 'camera=(), microphone=(), geolocation=()',
};

const OAUTH_SECURITY_HEADERS: Record<string, string> = {
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Content-Security-Policy': "frame-ancestors 'none'",
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'Permissions-Policy': 'camera=(), microphone=(), geolocation=()',
};

function isOAuthPath(pathname: string): boolean {
  return pathname === '/oauth' || pathname.startsWith('/oauth/');
}

function withSecurityHeaders(response: Response, pathname: string): Response {
  const headers = new Headers(response.headers);
  if (isOAuthPath(pathname)) {
    for (const [key, value] of Object.entries(OAUTH_SECURITY_HEADERS)) {
      headers.set(key, value);
    }
  } else {
    for (const [key, value] of Object.entries(SPA_SECURITY_HEADERS)) {
      if (!headers.has(key)) {
        headers.set(key, value);
      }
    }
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

export default {
  async fetch(request: Request, env: WorkerEnv): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname === BILLING_PATHS.sandbox) return billingCheckout(request, env, "sandbox");
    if (url.pathname === BILLING_PATHS.live) return billingCheckout(request, env, "live");

    // Same-origin Service Binding proxy for all ReaderPod API routes (zero CORS)
    if (url.pathname === '/v1' || url.pathname.startsWith('/v1/')) {
      try {
        return await env.API_GATEWAY.fetch(request);
      } catch (err) {
        console.error(
          JSON.stringify({
            message: 'api_gateway_proxy_failed',
            method: request.method,
            path: url.pathname,
            error: err instanceof Error ? err.message : String(err),
          }),
        );
        return new Response(
          JSON.stringify({
            code: 'gateway_unavailable',
            message: 'ReaderPod API gateway is temporarily unavailable.',
          }),
          {
            status: 502,
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              'Cache-Control': 'no-store',
            },
          },
        );
      }
    }

    // Serve static assets & SPA fallback from Cloudflare Workers Assets
    const assetResponse = await env.ASSETS.fetch(request);
    return withSecurityHeaders(assetResponse, url.pathname);
  },
};
