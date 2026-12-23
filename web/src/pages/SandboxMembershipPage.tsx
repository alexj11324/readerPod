import { useState } from 'react';
import { BrandMark } from '../components/BrandMark';
import { useReaderPodAuth } from '../lib/auth';

const messages: Record<string, string> = {
  checkout_unavailable: 'This test checkout is not available for your account.',
  sign_in_required: 'Sign in again to continue.',
  existing_membership: 'Your account already has a paid membership. Manage it through the original store.',
  membership_could_not_be_verified: 'Could not verify your membership. Try again in a moment.',
};

export function SandboxMembershipPage() {
  const { getToken } = useReaderPodAuth();
  const [pending, setPending] = useState(false);
  const [message, setMessage] = useState('');
  async function openCheckout() {
    setPending(true);
    setMessage('');
    try {
      const token = await getToken();
      if (!token) {
        setMessage(messages.sign_in_required);
        return;
      }
      const response = await fetch('/billing/sandbox-checkout', {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + token },
        cache: 'no-store',
      });
      const payload = await response.json() as { url?: string; code?: string };
      if (!response.ok || !payload.url) {
        setMessage(messages[payload.code ?? ''] ?? messages.checkout_unavailable);
        return;
      }
      const url = new URL(payload.url);
      if (url.origin !== 'https://pay.rev.cat' || url.username || url.password || url.search || url.hash) {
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
        <button type="button" onClick={() => void openCheckout()} disabled={pending}
          className="mt-6 rounded-xl bg-[var(--text-primary)] px-4 py-3 font-medium text-[var(--bg-canvas)] disabled:opacity-50">
          {pending ? 'Checking membership…' : 'Open test checkout'}
        </button>
        {message && <p className="mt-4 text-sm" role="status">{message}</p>}
      </div>
    </main>
  );
}
