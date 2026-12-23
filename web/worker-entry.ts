import { DurableObject } from 'cloudflare:workers';
import { CheckoutSlot as CheckoutSlotLogic } from './checkout-slot';
import worker, { type WorkerEnv } from './worker';

export default worker;

// Keep the platform adapter separate so unit tests can exercise the same slot
// logic and fetch handler without importing the Workers runtime in Node.
export class CheckoutSlot extends DurableObject<WorkerEnv> {
  private readonly slot: CheckoutSlotLogic;
  constructor(ctx: DurableObjectState, env: WorkerEnv) {
    super(ctx, env);
    this.slot = new CheckoutSlotLogic(ctx, env);
  }

  fetch(request: Request): Promise<Response> {
    return this.slot.fetch(request);
  }
}
