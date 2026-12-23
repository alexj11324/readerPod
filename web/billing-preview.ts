import type { WorkerEnv } from './worker';
import { createStripeSandboxCheckout, isStripePlan, validCheckoutAttempt } from './stripe-sandbox-checkout';

const STAGING_ORIGIN = 'https://readerpod-web-staging.orvilo-preview.workers.dev';
export const BILLING_PREVIEW_PATH = '/billing/sandbox-checkout';
const headers = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'private, no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
  Vary: 'Authorization',
};
const json = (body: object, status: number) =>
  new Response(JSON.stringify(body), { status, headers });

function subjectFromGatewayVerifiedToken(auth: string): string | null {
  const encoded = auth.split('.')[1];
  if (!encoded || !/^[A-Za-z0-9_-]+$/.test(encoded)) return null;
  try {
    const data = JSON.parse(atob(encoded.replace(/-/g, '+').replace(/_/g, '/'))) as { sub?: unknown };
    return typeof data.sub === 'string' && /^user_[A-Za-z0-9]{8,128}$/.test(data.sub)
      ? data.sub : null;
  } catch { return null; }
}

export async function sandboxCheckout(request: Request, env: WorkerEnv): Promise<Response> {
  const requestUrl = new URL(request.url);
  const plan = request.headers.get('X-ReaderPod-Checkout-Plan');
  const attempt = request.headers.get('X-ReaderPod-Checkout-Attempt');
  const allowlist = new Set((env.RC_SANDBOX_CHECKOUT_CLERK_SUBJECTS || '').split(',').map((s) => s.trim()));
  if (requestUrl.origin !== STAGING_ORIGIN || env.PUBLIC_APP_ORIGIN !== STAGING_ORIGIN) {
    return json({ code: 'checkout_unavailable' }, 404);
  }
  if (request.method !== 'POST' || request.headers.get('Origin') !== STAGING_ORIGIN || requestUrl.search) {
    return json({ code: 'checkout_unavailable' }, 403);
  }
  if (!isStripePlan(plan) || !validCheckoutAttempt(attempt)) {
    return json({ code: 'checkout_unavailable' }, 400);
  }
  const authorization = request.headers.get('Authorization') ?? '';
  if (authorization.length > 8192 || !/^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(authorization)) {
    return json({ code: 'sign_in_required' }, 401);
  }
  try {
    // The existing Gateway authenticates the exact bearer including issuer, signature,
    // environment, and product-account admission. Never trust a client-submitted user ID.
    const result = await env.API_GATEWAY.fetch(new Request(
      STAGING_ORIGIN + '/v1/sync/entitlements/me', {
        headers: { Authorization: authorization, Accept: 'application/json' },
        redirect: 'manual',
      },
    ));
    if (result.status === 401 || result.status === 403) return json({ code: 'sign_in_required' }, 401);
    if (result.status !== 200) return json({ code: 'membership_could_not_be_verified' }, 503);
    const subject = subjectFromGatewayVerifiedToken(authorization);
    if (!subject || !allowlist.has(subject)) return json({ code: 'checkout_unavailable' }, 403);
    const membership = await result.json() as { tier?: unknown; status?: unknown };
    if (!['free', 'plus', 'pro'].includes(String(membership.tier)) ||
        !['active', 'grace_period', 'expired'].includes(String(membership.status))) {
      return json({ code: 'membership_could_not_be_verified' }, 503);
    }
    if (membership.tier !== 'free' && membership.status !== 'expired') {
      return json({ code: 'existing_membership' }, 409);
    }
    const url = await createStripeSandboxCheckout({
      subject, plan, attempt, stagingOrigin: STAGING_ORIGIN,
      catalog: env.STRIPE_SANDBOX_PRICE_CATALOG, restrictedKey: env.STRIPE_SANDBOX_RESTRICTED_KEY,
      taxMode: env.STRIPE_SANDBOX_CHECKOUT_TAX_MODE,
    });
    return url ? json({ url }, 200) : json({ code: 'checkout_unavailable' }, 503);
  } catch {
    return json({ code: 'membership_could_not_be_verified' }, 503);
  }
}
