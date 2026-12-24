import { WebAnalyticsPreference } from '../components/WebAnalyticsPreference';
import React, { useEffect, useRef, useState } from 'react';
import { AlertCircle, CheckCircle2, Loader2 } from 'lucide-react';
import { BrandMark } from '../components/BrandMark';
import { CompactThemeToggle } from '../components/CompactThemeToggle';
import { useReaderPodAuth, type AuthContextValue, type ReaderPodUser } from './auth';
import { webFunnel } from './webFunnel';
import { initializeProductAccount, productAccountReady } from './productAccount';

type State = 'checking' | 'setup' | 'initializing' | 'ready' | 'failed';

export function ProductAccountGate({ children }: { children: React.ReactNode }) {
  const { mode, user, isSignedIn, getToken, signOut } = useReaderPodAuth();
  if (mode !== 'clerk' || !isSignedIn) return <>{children}</>;
  if (!user) {
    return (
      <main className="flex min-h-dvh items-center justify-center bg-[var(--bg-canvas)] p-6 text-[var(--text-primary)]">
        <div className="flex items-center gap-2.5 text-sm text-[var(--text-secondary)]">
          <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
          <p role="status">Checking your ReaderPod account…</p>
        </div>
      </main>
    );
  }
  return (
    <BoundAccountGate key={user.id} user={user} getToken={getToken} signOut={signOut}>
      {children}
    </BoundAccountGate>
  );
}

function BoundAccountGate({
  children,
  user,
  getToken,
  signOut,
}: Pick<AuthContextValue, 'getToken' | 'signOut'> & {
  user: ReaderPodUser;
  children: React.ReactNode;
}) {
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
      const created = await initializeProductAccount(() => token.current(), controller.signal);
      if (!(await productAccountReady(() => token.current(), controller.signal))) {
        throw new Error('ReaderPod did not confirm the account after setup.');
      }
      if (!controller.signal.aborted) {
        if (created === true) webFunnel().record('web_account_activated');
        setState('ready');
      }
    } catch (err: unknown) {
      if (controller.signal.aborted) return;
      setError(err instanceof Error ? err.message : 'Could not finish ReaderPod account setup.');
      setState('setup');
    }
  }

  if (state === 'ready') return <>{children}</>;

  const accountLabel = (user.email || user.fullName || 'ReaderPod Account').trim();

  return (
    <div className="flex min-h-dvh flex-col justify-between bg-[var(--bg-canvas)] px-5 py-6 text-[var(--text-primary)] sm:px-8 sm:py-8">
      <header className="mx-auto flex w-full max-w-[460px] items-center justify-between gap-4">
        <BrandMark />
        <CompactThemeToggle />
      </header>

      <main className="mx-auto my-10 w-full max-w-[460px]">
        <div className="rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-card)] p-7 text-left shadow-[var(--shadow-card)] sm:p-8">
          <div className="inline-flex max-w-full min-w-0 items-center gap-2 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/80 py-1 pl-1.5 pr-3">
            <span
              aria-hidden="true"
              className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-[var(--accent-brand)] text-[10px] font-semibold text-[var(--accent-brand-fg)] select-none"
            >
              {user.initials || 'R'}
            </span>
            <span className="min-w-0 truncate text-[12.5px] font-medium text-[var(--text-primary)]">
              {accountLabel}
            </span>
          </div>

          <h1 className="font-editorial mt-5 text-[26px] font-semibold leading-[1.18] tracking-[-0.02em] text-[var(--text-primary)]">
            {state === 'failed' ? 'Could not verify your account' : 'Set up your ReaderPod library'}
          </h1>
          <p className="mt-2 text-[14px] leading-[1.6] text-[var(--text-secondary)]">
            {state === 'failed'
              ? 'We could not confirm your ReaderPod account right now. Retry below or sign in with another account.'
              : 'Initialize your private ReaderPod library so articles, feeds, and highlights stay in sync on iPhone, iPad, and Web.'}
          </p>

          {state === 'setup' && (
            <ul className="mt-5 space-y-2 border-y border-[var(--border-hairline)] py-4 text-[13px] text-[var(--text-secondary)]">
              <li className="flex items-center gap-2.5">
                <CheckCircle2 className="h-4 w-4 shrink-0 text-[var(--accent-link)]" aria-hidden="true" />
                <span>Private reading Queue, Feeds, and Notebook sync</span>
              </li>
              <li className="flex items-center gap-2.5">
                <CheckCircle2 className="h-4 w-4 shrink-0 text-[var(--accent-link)]" aria-hidden="true" />
                <span>Silent 7-day trial for eligible new accounts, no card required</span>
              </li>
            </ul>
          )}

          {error && (
            <div
              role="alert"
              className="mt-5 flex items-start gap-2.5 rounded-xl border border-[var(--status-danger-border)] bg-[var(--status-danger-bg)] px-3.5 py-3 text-[13px] font-medium leading-relaxed text-[var(--status-danger-fg)]"
            >
              <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
              <span>{error}</span>
            </div>
          )}

          {(state === 'checking' || state === 'initializing') && (
            <div className="mt-5 flex items-center gap-2.5 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 px-3.5 py-3 text-[13px] text-[var(--text-secondary)]">
              <Loader2 className="h-4 w-4 shrink-0 animate-spin text-[var(--text-muted)]" aria-hidden="true" />
              <p role="status">
                {state === 'checking' ? 'Checking your account…' : 'Finishing setup…'}
              </p>
            </div>
          )}

          <div className="mt-6 flex flex-col-reverse gap-2.5 sm:flex-row sm:items-center sm:justify-end">
            <button
              type="button"
              onClick={() => void signOut()}
              className="inline-flex h-11 items-center justify-center rounded-xl border border-[var(--border-hairline)] px-4 text-[13.5px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
            >
              Sign out
            </button>
            {state === 'setup' && (
              <button
                type="button"
                onClick={() => void setup()}
                className="inline-flex h-11 items-center justify-center rounded-xl bg-[var(--accent-brand)] px-5 text-[13.5px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] active:scale-[0.99] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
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
                className="inline-flex h-11 items-center justify-center rounded-xl bg-[var(--accent-brand)] px-5 text-[13.5px] font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] active:scale-[0.99] focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[var(--accent-link)]"
              >
                Try again
              </button>
            )}
          </div>
        </div>
      </main>

      <footer className="mx-auto flex w-full max-w-[460px] flex-wrap items-center justify-between gap-3 text-[12px] text-[var(--text-faint)]">
        <WebAnalyticsPreference />
        <span>ReaderPod</span>
        <div className="flex items-center gap-4">
          <a
            href="https://getreaderpod.app/privacy"
            target="_blank"
            rel="noopener noreferrer"
            className="transition-colors hover:text-[var(--text-secondary)]"
          >
            Privacy
          </a>
          <a
            href="https://getreaderpod.app/terms"
            target="_blank"
            rel="noopener noreferrer"
            className="transition-colors hover:text-[var(--text-secondary)]"
          >
            Terms
          </a>
        </div>
      </footer>
    </div>
  );
}
