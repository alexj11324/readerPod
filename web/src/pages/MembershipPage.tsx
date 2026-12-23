import { useCallback, useEffect, useRef, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import {
  BILLING_PATHS, isQuoteRevision, isStripePlan, managedCheckoutUrl, membershipState, stripePlans,
  type BillingMode, type MembershipStatus, type MembershipTier, type PlanQuote, type StripePlan,
} from '../../checkout-contract';
import { BrandMark } from '../components/BrandMark';
import { useReaderPodAuth } from '../lib/auth';

const messages: Record<string, string> = {
  checkout_unavailable: 'Website checkout is unavailable right now.',
  sign_in_required: 'Sign in again to continue.',
  existing_membership: 'This account already has a paid membership. Manage it through the original store.',
  checkout_reconciliation_required: 'We could not confirm the earlier checkout. Contact ReaderPod support before making another payment.',
  checkout_quote_locked: 'An earlier checkout uses a different price. Wait for it to expire before checking out at the new price.',
  checkout_quote_changed: 'This price has changed. Refresh membership to check the current price.',
  checkout_in_progress: 'An earlier checkout has not finished. Select the same plan to reopen it, or return after it expires.',
  membership_could_not_be_verified: 'Could not confirm this account’s membership. Try again in a moment.',
};

const labels: Record<StripePlan, string> = {
  'plus-monthly': 'Plus monthly', 'plus-yearly': 'Plus yearly',
  'pro-monthly': 'Pro monthly', 'pro-yearly': 'Pro yearly',
};
const usd = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });

type View = { tier: MembershipTier; status: MembershipStatus; plans: PlanQuote[] };
function checkoutView(value: unknown): View | null {
  if (!membershipState(value)) return null;
  const plans = (value as { plans?: unknown }).plans;
  if (!Array.isArray(plans)) return null;
  if (value.tier !== 'free' && value.status !== 'expired') return plans.length === 0 ? { ...value, plans } : null;
  if (plans.length !== stripePlans.length ||
      !plans.every(item => item && isStripePlan(item.plan) && item.currency === 'usd' &&
        Number.isSafeInteger(item.amount) && item.amount > 0 && isQuoteRevision(item.revision)) ||
      new Set(plans.map(item => item.plan)).size !== stripePlans.length) return null;
  return { ...value, plans };
}

const browserNavigate = (url: string) => window.location.assign(url);

export function MembershipPage({ mode, navigate = browserNavigate }: { mode: BillingMode; navigate?: (url: string) => void }) {
  const { getToken, user } = useReaderPodAuth();
  const [params] = useSearchParams();
  const returned = params.get('result');
  const [pending, setPending] = useState(false);
  const [loading, setLoading] = useState(true);
  const [message, setMessage] = useState('');
  const [plan, setPlan] = useState<StripePlan>('plus-monthly');
  const [view, setView] = useState<View | null>(null);
  const busy = useRef(false);
  const path = BILLING_PATHS[mode];

  const load = useCallback(async (signal: AbortSignal) => {
    setLoading(true);
    setMessage('');
    setView(null);
    try {
      const token = await getToken();
      if (signal.aborted) return;
      if (!token) { setMessage(messages.sign_in_required); return; }
      const response = await fetch(path, {
        headers: { Authorization: 'Bearer ' + token }, cache: 'no-store', redirect: 'error', signal,
      });
      const payload = await response.json() as { code?: string };
      if (signal.aborted) return;
      const current = response.ok ? checkoutView(payload) : null;
      if (current) setView(current);
      else setMessage(messages[payload.code ?? ''] ?? messages.checkout_unavailable);
    } catch {
      if (!signal.aborted) setMessage(messages.membership_could_not_be_verified);
    } finally {
      if (!signal.aborted) setLoading(false);
    }
  }, [getToken, path]);

  const refresh = useRef<AbortController | null>(null);
  const reload = useCallback(() => {
    refresh.current?.abort();
    const controller = new AbortController();
    refresh.current = controller;
    void load(controller.signal);
  }, [load]);

  const checkout = useRef<AbortController | null>(null);
  const buyer = useRef(user?.id);
  buyer.current = user?.id;
  useEffect(() => {
    reload();
    return () => { refresh.current?.abort(); checkout.current?.abort(); };
  }, [reload, user?.id]);

  async function openCheckout() {
    const quote = view?.plans.find(item => item.plan === plan);
    if (busy.current || !quote) return;
    busy.current = true;
    setPending(true);
    setMessage('');
    const requestedBuyer = user?.id;
    const controller = new AbortController();
    checkout.current = controller;
    try {
      const token = await getToken();
      if (controller.signal.aborted) return;
      if (!token || buyer.current !== requestedBuyer) {
        setMessage(messages.sign_in_required);
        return;
      }
      const response = await fetch(path, {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + token, 'X-ReaderPod-Checkout-Plan': plan, 'X-ReaderPod-Checkout-Quote': quote.revision },
        cache: 'no-store', redirect: 'error', signal: controller.signal,
      });
      const payload = await response.json() as { id?: unknown; url?: unknown; code?: string };
      if (controller.signal.aborted || buyer.current !== requestedBuyer) return;
      if (!response.ok) {
        setMessage(messages[payload.code ?? ''] ?? messages.checkout_unavailable);
        return;
      }
      const url = managedCheckoutUrl(payload.url, payload.id, mode);
      if (!url) throw new Error('Unexpected checkout destination');
      navigate(url);
    } catch {
      if (!controller.signal.aborted) setMessage(messages.membership_could_not_be_verified);
    } finally {
      busy.current = false;
      setPending(false);
    }
  }

  return (
    <main className="min-h-screen bg-[var(--bg-canvas)] px-6 py-14 text-[var(--text-primary)]">
      <div className="mx-auto max-w-md">
        <BrandMark />
        {mode === 'sandbox' && <p className="mt-8 text-xs font-medium text-[var(--text-muted)]">SANDBOX · No real payment</p>}
        <h1 className="mt-8 text-3xl font-semibold">ReaderPod membership</h1>
        {returned === 'submitted' && <p className="mt-3" role="status">
          You returned from checkout. Check your membership below. It updates after payment is confirmed.
        </p>}
        {returned === 'canceled' && <p className="mt-3" role="status">You left checkout before finishing. You can reopen it below.</p>}
        <p className="mt-4">
          {loading ? 'Checking membership…' : view ? 'Current membership: ' +
            (view.status === 'expired' || view.tier === 'free' ? 'Free' : view.tier === 'pro' ? 'Pro' : 'Plus') : 'Membership not verified'}
        </p>
        {view && view.plans.length > 0 && <>
          <p className="mt-3 leading-relaxed text-[var(--text-secondary)]">
            Website subscriptions renew automatically until canceled. Stripe shows the final price and any applicable tax before you pay.
          </p>
          <label className="mt-5 block text-sm font-medium">
            {mode === 'sandbox' ? 'Test plan' : 'Plan'}
            <select value={plan} disabled={pending} onChange={event => {
              if (isStripePlan(event.target.value)) setPlan(event.target.value);
            }} className="ml-3 rounded border border-[var(--text-muted)] px-2 py-1">
              {view.plans.map(quote => <option key={quote.plan} value={quote.plan}>
                {labels[quote.plan]} · {usd.format(quote.amount / 100)} USD
              </option>)}
            </select>
          </label>
          <button type="button" onClick={() => void openCheckout()} disabled={pending}
            className="mt-6 rounded-xl bg-[var(--text-primary)] px-4 py-3 font-medium text-[var(--bg-canvas)] disabled:opacity-50">
            {pending ? 'Opening checkout…' : mode === 'sandbox' ? 'Open test checkout' : 'Continue to checkout'}
          </button>
        </>}
        <button type="button" onClick={reload} disabled={loading || pending}
          className="ml-4 mt-6 underline disabled:opacity-50">Refresh membership</button>
        {message && <p className="mt-4 text-sm" role="status">{message}</p>}
        <p className="mt-6 text-sm leading-relaxed text-[var(--text-secondary)]">
          Stripe sells website subscriptions through Link and handles applicable sales tax, VAT and GST where covered.
          Link emails invoices and receipts. <a className="underline" href="https://app.link.com/">Manage or cancel website billing in Link</a>,
          or <a className="underline" href="https://support.link.com/topics/sold-through-link">ask Link about a payment or refund</a>.
          App Store subscriptions are managed separately through Apple.
        </p>
        <p className="mt-3 text-sm">
          <a className="underline" href="https://getreaderpod.app/terms">Terms</a> ·{' '}
          <a className="underline" href="https://getreaderpod.app/privacy">Privacy</a> ·{' '}
          <a className="underline" href="https://getreaderpod.app/support">ReaderPod support</a>
        </p>
      </div>
    </main>
  );
}
