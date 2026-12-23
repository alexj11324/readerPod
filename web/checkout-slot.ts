import { BILLING_ORIGINS, isQuoteRevision, isStripePlan, type BillingMode, type StripePlan } from './checkout-contract';
import { createStripeCheckout, existingCheckout, recoverStripeSession, stripeConfig, stripePrice } from './stripe-checkout';
import type { WorkerEnv } from './worker';

type Slot = {
  plan: StripePlan; priceId: string; revision: string; idempotency: string; createdAt: number; expiresAt: number;
  id?: string; attempted?: boolean; requestId?: string;
};

const SLOT = 'checkout';
const unavailable = () => Response.json({ code: 'checkout_unavailable' }, { status: 503 });
const quoteChanged = () => Response.json({ code: 'checkout_quote_changed' }, { status: 409 });
const quoteLocked = () => Response.json({ code: 'checkout_quote_locked' }, { status: 409 });
const reconciliation = () => Response.json({ code: 'checkout_reconciliation_required' }, { status: 409 });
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
    const body = await request.json() as { subject?: unknown; plan?: unknown; mode?: unknown; revision?: unknown };
    const { subject, plan, revision } = body;
    if (request.method !== 'POST' || typeof subject !== 'string' || !/^user_[A-Za-z0-9]{8,128}$/.test(subject) ||
        !isStripePlan(plan) || !isQuoteRevision(revision) || (body.mode !== 'live' && body.mode !== 'sandbox')) return unavailable();
    const mode: BillingMode = body.mode;
    const live = mode === 'live';
    if (this.env.PUBLIC_APP_ORIGIN !== BILLING_ORIGINS[mode] ||
        (live && this.env.STRIPE_LIVE_MANAGED_CHECKOUT_ENABLED !== 'true')) return unavailable();
    const config = stripeConfig(mode,
      live ? this.env.STRIPE_LIVE_RESTRICTED_KEY : this.env.STRIPE_SANDBOX_RESTRICTED_KEY,
      live ? this.env.STRIPE_LIVE_PRICE_CATALOG : this.env.STRIPE_SANDBOX_PRICE_CATALOG);
    if (!config) return unavailable();

    let slot = await this.state.storage.get<Slot>(SLOT);
    if (slot?.attempted && !slot.id && Date.now() / 1000 >= slot.expiresAt - 31 * 60) {
      // A retry with an imminently expiring timestamp isn't useful for a new
      // create, and repeating beyond the idempotency lifetime is unsafe.
      const id = await recoverStripeSession(config, subject, slot.idempotency, slot.createdAt);
      if (!id) return reconciliation();
      slot = { ...slot, id };
      await this.state.storage.put(SLOT, slot);
    }
    if (slot?.id) {
      const existing = await existingCheckout(config, subject, slot.id, slot.idempotency);
      if (existing.status === 'open') {
        if (slot.plan !== plan) return occupied();
        const current = await stripePrice(config, plan);
        if (!current) return unavailable();
        if (current.revision !== slot.revision) return quoteLocked();
        return current.revision === revision ? Response.json({ id: existing.id, url: existing.url }) : quoteChanged();
      }
      if (existing.status !== 'terminal') return occupied();
      await this.state.storage.delete(SLOT);
      slot = undefined;
    }
    if (slot && slot.plan !== plan) return occupied();
    if (slot) {
      const current = await stripePrice(config, plan);
      if (!current) return unavailable();
      if (current.revision !== slot.revision) return quoteLocked();
      if (slot.revision !== revision) return quoteChanged();
    }
    if (!slot) {
      const quote = await stripePrice(config, plan);
      if (!quote) return unavailable();
      if (quote.revision !== revision) return quoteChanged();
      const createdAt = Math.floor(Date.now() / 1000);
      slot = { plan, priceId: config.catalog[plan], revision, idempotency: crypto.randomUUID(),
        createdAt, expiresAt: createdAt + 35 * 60 };
    }
    const firstAttempt = !slot.attempted;
    // Write ahead before any possible provider side effect. A subsequent
    // validation error cannot disprove an earlier ambiguous request.
    await this.state.storage.put(SLOT, { ...slot, attempted: true });
    const session = await createStripeCheckout({
      config, subject, priceId: slot.priceId, attempt: slot.idempotency,
      origin: BILLING_ORIGINS[mode], expiresAt: slot.expiresAt,
    });
    if (session.status === 'rejected' && firstAttempt) {
      await this.state.storage.delete(SLOT);
      return unavailable();
    }
    if (session.status !== 'created') {
      if (session.requestId) await this.state.storage.put(SLOT, { ...slot, attempted: true, requestId: session.requestId });
      return unavailable();
    }
    await this.state.storage.put<Slot>(SLOT, { ...slot, attempted: true, id: session.id });
    return Response.json({ id: session.id, url: session.url });
  }
}
