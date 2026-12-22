import React, { useEffect, useRef, useState } from 'react';
import { Loader2 } from 'lucide-react';
import { BrandMark } from '../components/BrandMark';
import { useReaderPodAuth, type AuthContextValue } from './auth';
import { initializeProductAccount, productAccountReady } from './productAccount';

type State = 'checking' | 'setup' | 'initializing' | 'ready' | 'failed';

export function ProductAccountGate({ children }: { children: React.ReactNode }) {
  const { mode, user, isSignedIn, getToken, signOut } = useReaderPodAuth();
  if (mode !== 'clerk' || !isSignedIn) return <>{children}</>;
  if (!user) {
    return (
      <main className="flex min-h-screen items-center justify-center bg-[var(--bg-canvas)] p-6">
        <div className="flex items-center gap-2.5 text-sm text-[var(--text-secondary)]">
          <Loader2 className="h-4 w-4 animate-spin" />
          <p role="status">Checking your ReaderPod account…</p>
        </div>
      </main>
    );
  }
  return (
    <BoundAccountGate key={user.id} getToken={getToken} signOut={signOut}>
      {children}
    </BoundAccountGate>
  );
}

function BoundAccountGate({
  children,
  getToken,
  signOut,
}: Pick<AuthContextValue, 'getToken' | 'signOut'> & { children: React.ReactNode }) {
  const [state, setState] = useState<State>('checking');
  const [error, setError] = useState('');
  const [retry, setRetry] = useState(0);
  const active = useRef<AbortController | null>(null);
  const token = useRef(getToken);
  token.current = getToken;

  useEffect(() => {
    const controller = new AbortController();
    active.current = controller;
    void productAccountReady(() => token.current(), controller.signal)
      .then((ready) => {
        if (!controller.signal.aborted) setState(ready ? 'ready' : 'setup');
      })
      .catch((err: unknown) => {
        if (controller.signal.aborted) return;
        setError(err instanceof Error ? err.message : 'Could not check your ReaderPod account.');
        setState('failed');
      });
    return () => {
      controller.abort();
      active.current?.abort();
    };
  }, [retry]);

  async function setup() {
    if (state !== 'setup') return;
    if (active.current?.signal.aborted) return;
    active.current?.abort();
    const controller = new AbortController();
    active.current = controller;
    setError('');
    setState('initializing');
    try {
      await initializeProductAccount(() => token.current(), controller.signal);
      if (!(await productAccountReady(() => token.current(), controller.signal))) {
        throw new Error('ReaderPod did not confirm the account after setup.');
      }
      if (!controller.signal.aborted) setState('ready');
    } catch (err: unknown) {
      if (controller.signal.aborted) return;
      setError(err instanceof Error ? err.message : 'Could not finish ReaderPod account setup.');
      setState('setup');
    }
  }

  if (state === 'ready') return <>{children}</>;

  return (
    <main className="flex min-h-screen flex-col items-center justify-center bg-[var(--bg-canvas)] p-6">
      <div className="mb-6">
        <BrandMark />
      </div>
      <div className="rp-card w-full max-w-md space-y-4 p-7 text-center shadow-sm">
        <h1 className="text-xl font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
          Set up ReaderPod
        </h1>
        <p className="text-sm leading-relaxed text-[var(--text-secondary)]">
          Use your ReaderPod account to keep your library and notes in sync on every device.
        </p>

        {error && (
          <p
            role="alert"
            className="rounded-xl bg-red-50 px-3.5 py-2.5 text-xs font-medium text-red-700 dark:bg-red-950/50 dark:text-red-300"
          >
            {error}
          </p>
        )}

        {(state === 'checking' || state === 'initializing') && (
          <div className="flex items-center justify-center gap-2 py-2 text-xs text-[var(--text-muted)]">
            <Loader2 className="h-4 w-4 animate-spin" />
            <p role="status">
              {state === 'checking' ? 'Checking your account…' : 'Finishing setup…'}
            </p>
          </div>
        )}

        <div className="flex items-center justify-center gap-3 pt-2">
          {state === 'setup' && (
            <button
              type="button"
              onClick={() => void setup()}
              className="rounded-full bg-[var(--text-primary)] px-5 py-2.5 text-sm font-medium text-[var(--bg-card)] transition-opacity hover:opacity-90 active:scale-[0.98]"
            >
              Finish setup
            </button>
          )}
          {state === 'failed' && (
            <button
              type="button"
              onClick={() => {
                setError('');
                setState('checking');
                setRetry((n) => n + 1);
              }}
              className="rounded-full bg-[var(--text-primary)] px-5 py-2.5 text-sm font-medium text-[var(--bg-card)] transition-opacity hover:opacity-90 active:scale-[0.98]"
            >
              Try again
            </button>
          )}
          <button
            type="button"
            onClick={() => void signOut()}
            className="rounded-full border border-[var(--border-hairline)] px-4 py-2.5 text-sm font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)]"
          >
            Sign out
          </button>
        </div>
      </div>
    </main>
  );
}
