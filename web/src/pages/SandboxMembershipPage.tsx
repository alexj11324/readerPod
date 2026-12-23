import { useRef, useState } from 'react';
import type { StripePlan } from '../../stripe-sandbox-checkout';
import { BrandMark } from '../components/BrandMark';
import { useReaderPodAuth } from '../lib/auth';

const messages: Record<string, string> = {
  checkout_unavailable: 'This test checkout is not available for your account.',
  sign_in_required: 'Sign in again to continue.',
  existing_membership: 'Your account already has a paid membership. Manage it through the original store.',
  membership_could_not_be_verified: 'Could not verify your membership. Try again in a moment.',
};

const testPlans: { id: StripePlan; label: string }[] = [
  { id: 'plus-monthly', label: 'Plus monthly' }, { id: 'plus-yearly', label: 'Plus yearly' },
  { id: 'pro-monthly', label: 'Pro monthly' }, { id: 'pro-yearly', label: 'Pro yearly' },
];

export function SandboxMembershipPage() {
  const { getToken } = useReaderPodAuth();
  const [pending, setPending] = useState(false);
  const [message, setMessage] = useState('');
  const [plan, setPlan] = useState<StripePlan>('plus-monthly');
  const checkoutAttempts = useRef<Partial<Record<StripePlan, string>>>({});
  async function openCheckout() {
    setPending(true);
    setMessage('');
    try {
      const token = await getToken();
      if (!token) {
        setMessage(messages.sign_in_required);
        return;
      }
      const attempt = checkoutAttempts.current[plan] ??= crypto.randomUUID();
      const response = await fetch('/billing/sandbox-checkout', {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + token,
          'X-ReaderPod-Checkout-Plan': plan, 'X-ReaderPod-Checkout-Attempt': attempt },
        cache: 'no-store',
      });
      const payload = await response.json() as { url?: string; code?: string };
      if (!response.ok || !payload.url) {
        setMessage(messages[payload.code ?? ''] ?? messages.checkout_unavailable);
        return;
      }
      const url = new URL(payload.url);
      if (url.origin !== 'https://checkout.stripe.com' || url.username || url.password ||
          !url.pathname.startsWith('/c/pay/cs_test_')) {
        throw new Error('Unexpected checkout destination');
      }
      window.location.assign(url.href);
    } catch {
      setMessage(messages.membership_could_not_be_verified);
    } finally {
      setPending(false);
    }
  }
  return (
    <main className="min-h-screen bg-[var(--bg-canvas)] px-6 py-14 text-[var(--text-primary)]">
      <div className="mx-auto max-w-md">
        <BrandMark />
        <p className="mt-8 text-xs font-medium text-[var(--text-muted)]">SANDBOX</p>
        <h1 className="mt-2 text-3xl font-semibold">ReaderPod membership</h1>
        <p className="mt-3 leading-relaxed text-[var(--text-secondary)]">
          Use the test checkout to compare Plus and Pro and their monthly and yearly prices.
          No real payment is taken. Existing App Store subscriptions are managed through Apple.
        </p>
        <label className="mt-5 block text-sm font-medium">
          Test plan
          <select value={plan} disabled={pending} onChange={(event) => {
            const selected = testPlans.find((item) => item.id === event.target.value);
            if (selected) setPlan(selected.id);
          }} className="ml-3 rounded border border-[var(--text-muted)] px-2 py-1">
            {testPlans.map((item) => <option key={item.id} value={item.id}>{item.label}</option>)}
          </select>
        </label>
        <button type="button" onClick={() => void openCheckout()} disabled={pending}
          className="mt-6 rounded-xl bg-[var(--text-primary)] px-4 py-3 font-medium text-[var(--bg-canvas)] disabled:opacity-50">
          {pending ? 'Checking membership…' : 'Open test checkout'}
        </button>
        {message && <p className="mt-4 text-sm" role="status">{message}</p>}
      </div>
    </main>
  );
}
