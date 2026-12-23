import { BILLING_ORIGINS, isStripePlan, type BillingMode, type StripePlan } from './checkout-contract';
import { createStripeCheckout, existingCheckout, stripeConfig, stripePrice } from './stripe-checkout';
import type { WorkerEnv } from './worker';

type Slot = { plan: StripePlan; priceId: string; idempotency: string; expiresAt: number; id?: string };

const SLOT = 'checkout';
const unavailable = () => Response.json({ code: 'checkout_unavailable' }, { status: 503 });
const occupied = () => Response.json({ code: 'checkout_in_progress' }, { status: 409 });

// One durable slot per verified Clerk subject. Exposed only through its Worker
// binding, never via an independent route or by a caller-supplied subject.
interface CheckoutSlotState {
  storage: {
    get<T>(key: string): Promise<T | undefined>;
    put<T>(key: string, value: T): Promise<void>;
    delete(key: string): Promise<boolean>;
  };
}

export class CheckoutSlot {
  private queue = Promise.resolve();

  constructor(private state: CheckoutSlotState, private env: WorkerEnv) {}

  fetch(request: Request): Promise<Response> {
    // Durable Object storage gates cover storage writes, not awaited Stripe I/O.
    // Serialize the whole decision so simultaneous tabs cannot mint two sessions.
    const result = this.queue.then(() => this.checkout(request)).catch(unavailable);
    this.queue = result.then(() => undefined);
    return result;
  }

  private async checkout(request: Request): Promise<Response> {
    const body = await request.json() as { subject?: unknown; plan?: unknown; mode?: unknown };
    const { subject, plan } = body;
    if (request.method !== 'POST' || typeof subject !== 'string' || !/^user_[A-Za-z0-9]{8,128}$/.test(subject) ||
        !isStripePlan(plan) || (body.mode !== 'live' && body.mode !== 'sandbox')) return unavailable();
    const mode: BillingMode = body.mode;
    const live = mode === 'live';
    if (this.env.PUBLIC_APP_ORIGIN !== BILLING_ORIGINS[mode] ||
        (live && this.env.STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED !== 'true')) return unavailable();
    const config = stripeConfig(mode,
      live ? this.env.STRIPE_LIVE_RESTRICTED_KEY : this.env.STRIPE_SANDBOX_RESTRICTED_KEY,
      live ? this.env.STRIPE_LIVE_PRICE_CATALOG : this.env.STRIPE_SANDBOX_PRICE_CATALOG);
    if (!config) return unavailable();

    let slot = await this.state.storage.get<Slot>(SLOT);
    if (slot?.id) {
      const existing = await existingCheckout(config, subject, slot.id);
      if (existing.status === 'open') return slot.plan === plan ? Response.json({ id: existing.id, url: existing.url }) : occupied();
      if (existing.status !== 'terminal') return occupied();
      await this.state.storage.delete(SLOT);
      slot = undefined;
    }
    if (slot && slot.plan !== plan) return occupied();
    if (!slot) {
      if (!(await stripePrice(config, plan))) return unavailable();
      slot = {
        plan, priceId: config.catalog[plan], idempotency: crypto.randomUUID(),
        expiresAt: Math.floor(Date.now() / 1000) + 35 * 60,
      };
      // Persist the exact attempt before Stripe. An unknown provider result
      // cannot reopen a second slot. Never retry beyond Stripe's key lifetime.
      await this.state.storage.put(SLOT, slot);
    }
    if (Date.now() / 1000 > slot.expiresAt + 22 * 60 * 60) return occupied();
    const session = await createStripeCheckout({
      config, subject, priceId: slot.priceId, attempt: slot.idempotency,
      origin: BILLING_ORIGINS[mode], expiresAt: slot.expiresAt,
    });
    if (!session) return unavailable();
    await this.state.storage.put<Slot>(SLOT, { ...slot, id: session.id });
    return Response.json(session);
  }
}
