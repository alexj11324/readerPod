import { useEffect, useState } from 'preact/hooks';
import { browser } from '@wxt-dev/browser';
import { sendMessage } from '../../lib/messaging';

const OPTIONAL_HOST_ORIGINS = ['https://*/*', 'http://*/*'];

export function App() {
  const [loading, setLoading] = useState(true);
  const [authenticated, setAuthenticated] = useState(false);
  const [userEmail, setUserEmail] = useState<string | null>(null);
  const [pendingRetries, setPendingRetries] = useState(0);
  const [autoRestore, setAutoRestore] = useState(false);
  const [hasOptionalHostPermission, setHasOptionalHostPermission] = useState(false);
  const [busySignIn, setBusySignIn] = useState(false);
  const [busySignOut, setBusySignOut] = useState(false);
  const [busyAutoRestore, setBusyAutoRestore] = useState(false);
  const [feedback, setFeedback] = useState<string | null>(null);

  const loadState = async () => {
    setLoading(true);
    try {
      const [auth, hlState] = await Promise.all([
        sendMessage('getAuthStatus', undefined),
        sendMessage('getTabHighlighterState', { tabId: 0 }),
      ]);
      setAuthenticated(auth.authenticated);
      setUserEmail(auth.userEmail);
      setPendingRetries(auth.pendingRetries);
      setAutoRestore(hlState.autoRestore);
      setHasOptionalHostPermission(hlState.hasOptionalHostPermission);
    } catch {
      setAuthenticated(false);
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    void loadState();
  }, []);

  useEffect(() => {
    const onFocus = () => {
      void loadState();
    };
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, []);

  const handleSignIn = async () => {
    setBusySignIn(true);
    setFeedback(null);
    try {
      const res = await sendMessage('startOAuthSignIn', undefined);
      if (!res.ok) {
        setFeedback(res.error || 'Could not start sign-in.');
      }
    } finally {
      setBusySignIn(false);
    }
  };

  const handleSignOut = async () => {
    setBusySignOut(true);
    setFeedback(null);
    try {
      await sendMessage('signOut', undefined);
      setAuthenticated(false);
      setUserEmail(null);
      setAutoRestore(false);
      setPendingRetries(0);
      setFeedback('Signed out and disconnected this browser.');
    } finally {
      setBusySignOut(false);
    }
  };

  const handleToggleAutoRestore = async () => {
    if (!authenticated || busyAutoRestore) return;
    setBusyAutoRestore(true);
    setFeedback(null);

    const nextEnabled = !autoRestore;
    try {
      if (nextEnabled && !hasOptionalHostPermission) {
        let granted = false;
        try {
          granted = await browser.permissions.request({
            origins: OPTIONAL_HOST_ORIGINS,
          });
        } catch {
          granted = false;
        }
        if (!granted) {
          setFeedback('Site access permission is required to auto-restore highlights on revisit.');
          return;
        }
        setHasOptionalHostPermission(true);
      }

      const res = await sendMessage('setAutoRestoreEnabled', { enabled: nextEnabled });
      if (!res.ok) {
        setFeedback(res.error || 'Could not update highlight auto-restore.');
        return;
      }
      setAutoRestore(res.enabled);
      setFeedback(
        res.enabled
          ? 'Highlights will now appear automatically when you revisit saved pages.'
          : 'Auto-restore turned off. Highlights still appear when you save or right-click a page.',
      );
    } finally {
      setBusyAutoRestore(false);
    }
  };

  return (
    <main class="mx-auto max-w-[600px] px-6 py-12" data-testid="options-page">
      {/* Header */}
      <header class="flex items-center gap-3.5 pb-8 border-b border-[var(--rp-border)]">
        <img
          src="/icons/icon-128.png"
          alt="ReaderPod"
          class="h-10 w-10 rounded-[10px] select-none"
        />
        <div>
          <h1 class="text-[20px] font-semibold tracking-[-0.025em] text-[var(--rp-ink)] leading-tight">
            ReaderPod Extension
          </h1>
          <p class="mt-0.5 text-[13px] text-[var(--rp-ink-muted)]">
            Manage your connected account and open-web highlight preferences.
          </p>
        </div>
      </header>

      {feedback && (
        <div
          role="status"
          data-testid="options-feedback"
          class="mt-6 rounded-xl border border-[var(--rp-border)] bg-[var(--rp-surface)] px-4 py-3 text-[13px] text-[var(--rp-ink-secondary)]"
        >
          {feedback}
        </div>
      )}

      {/* Account Card */}
      <section class="mt-6 rounded-2xl border border-[var(--rp-border)] bg-[var(--rp-surface)] p-5">
        <div class="flex flex-wrap items-center justify-between gap-4">
          <div class="min-w-0">
            <h2 class="text-[14px] font-semibold tracking-[-0.01em] text-[var(--rp-ink)]">
              Account
            </h2>
            {loading ? (
              <p class="mt-1 text-[13px] text-[var(--rp-ink-muted)]">Checking session…</p>
            ) : authenticated ? (
              <p
                class="mt-1 text-[13px] text-[var(--rp-ink-secondary)] truncate"
                data-testid="options-account-email"
              >
                {userEmail || 'Connected to ReaderPod'}
              </p>
            ) : (
              <p
                class="mt-1 text-[13px] text-[var(--rp-ink-muted)]"
                data-testid="options-signed-out-label"
              >
                Not signed in. Connect your account to save pages and sync highlights.
              </p>
            )}
            {authenticated && pendingRetries > 0 && (
              <p class="mt-1 text-[12px] text-[var(--rp-ink-muted)]">
                {pendingRetries} pending item{pendingRetries === 1 ? '' : 's'} queued for sync.
              </p>
            )}
          </div>

          {!loading &&
            (authenticated ? (
              <button
                type="button"
                disabled={busySignOut}
                onClick={() => void handleSignOut()}
                data-testid="signout-btn"
                class="h-9 shrink-0 rounded-lg border border-[var(--rp-danger-border)] bg-[var(--rp-danger-bg)] px-3.5 text-[13px] font-medium text-[var(--rp-danger-fg)] transition hover:opacity-85 disabled:opacity-50"
              >
                {busySignOut ? 'Signing out…' : 'Sign out'}
              </button>
            ) : (
              <button
                type="button"
                disabled={busySignIn}
                onClick={() => void handleSignIn()}
                data-testid="options-signin-btn"
                class="h-9 shrink-0 rounded-lg bg-[var(--rp-btn-bg)] px-4 text-[13px] font-medium text-[var(--rp-btn-fg)] transition hover:bg-[var(--rp-btn-hover)] disabled:opacity-50"
              >
                {busySignIn ? 'Opening…' : 'Sign in with ReaderPod'}
              </button>
            ))}
        </div>
      </section>

      {/* Open-Web Highlighting Card */}
      <section class="mt-4 rounded-2xl border border-[var(--rp-border)] bg-[var(--rp-surface)] p-5">
        <div class="flex items-start justify-between gap-4">
          <div class="min-w-0">
            <h2 class="text-[14px] font-semibold tracking-[-0.01em] text-[var(--rp-ink)]">
              Auto-restore highlights on revisit
            </h2>
            <p class="mt-1 text-[13px] leading-relaxed text-[var(--rp-ink-muted)]">
              Automatically show your saved ReaderPod highlights when you revisit pages on the open
              web. Requires optional site access permission.
            </p>
          </div>

          <button
            type="button"
            role="switch"
            aria-checked={autoRestore}
            aria-label="Auto-restore highlights on revisit"
            disabled={!authenticated || loading || busyAutoRestore}
            onClick={() => void handleToggleAutoRestore()}
            data-testid="auto-restore-toggle"
            class={[
              'relative mt-0.5 inline-flex h-6 w-11 shrink-0 items-center rounded-full border transition-colors duration-150 disabled:opacity-45',
              autoRestore
                ? 'border-transparent bg-[var(--rp-btn-bg)]'
                : 'border-[var(--rp-border)] bg-[var(--rp-subtle)]',
            ].join(' ')}
          >
            <span
              class={[
                'inline-block h-4 w-4 rounded-full shadow-xs transition-transform duration-150',
                autoRestore
                  ? 'translate-x-5 bg-[var(--rp-btn-fg)]'
                  : 'translate-x-1 bg-[var(--rp-surface)]',
              ].join(' ')}
            />
          </button>
        </div>
      </section>

      {/* Shortcuts & Context Menu Guide */}
      <section class="mt-4 rounded-2xl border border-[var(--rp-border)] bg-[var(--rp-surface)] p-5">
        <h2 class="text-[14px] font-semibold tracking-[-0.01em] text-[var(--rp-ink)]">
          Quick actions & shortcuts
        </h2>
        <dl class="mt-3.5 divide-y divide-[var(--rp-border)] text-[13px]">
          <div class="flex items-center justify-between gap-4 py-2.5">
            <dt class="text-[var(--rp-ink-secondary)]">Save current page to Queue</dt>
            <dd class="font-mono text-[12px] text-[var(--rp-ink)] bg-[var(--rp-subtle)] px-2 py-0.5 rounded-md border border-[var(--rp-border)]">
              Alt+Shift+S
            </dd>
          </div>
          <div class="flex items-center justify-between gap-4 py-2.5">
            <dt class="text-[var(--rp-ink-secondary)]">Highlight selected text</dt>
            <dd class="font-mono text-[12px] text-[var(--rp-ink)] bg-[var(--rp-subtle)] px-2 py-0.5 rounded-md border border-[var(--rp-border)]">
              Alt+Shift+H
            </dd>
          </div>
          <div class="flex items-center justify-between gap-4 py-2.5">
            <dt class="text-[var(--rp-ink-secondary)]">Save private page snapshot</dt>
            <dd class="text-[12.5px] text-[var(--rp-ink-muted)]">Right-click any page</dd>
          </div>
          <div class="flex items-center justify-between gap-4 pt-2.5">
            <dt class="text-[var(--rp-ink-secondary)]">Toggle Highlighter Mode</dt>
            <dd class="text-[12.5px] text-[var(--rp-ink-muted)]">Right-click any page</dd>
          </div>
        </dl>
      </section>
    </main>
  );
}
