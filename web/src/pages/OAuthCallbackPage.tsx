import { useEffect, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { AlertCircle, CheckCircle2, Loader2 } from 'lucide-react';
import { BrandMark } from '../components/BrandMark';

interface ExtensionRuntimeLike {
  sendMessage?: (
    extensionId: string,
    message: unknown,
    callback?: (response: unknown) => void,
  ) => void;
  lastError?: { message?: string };
}

declare global {
  interface Window {
    chrome?: {
      runtime?: ExtensionRuntimeLike;
    };
  }
}

type CallbackStatus =
  | { kind: 'connecting' }
  | { kind: 'connected' }
  | { kind: 'cancelled' }
  | { kind: 'error'; message: string };

const EXTENSION_ID_RE = /^[a-p]{32}$/;

/**
 * Pure OAuth 2.0 Callback Page (`/oauth/callback`).
 * Delivers `{ type: "READERPOD_OAUTH_CALLBACK", code, state }` directly to the
 * browser extension runtime and strips query params from browser history.
 * 100% browser-neutral copy; ZERO manual token UI.
 */
export function OAuthCallbackPage() {
  const [searchParams] = useSearchParams();
  const [status, setStatus] = useState<CallbackStatus>({ kind: 'connecting' });
  const dispatchedRef = useRef(false);

  useEffect(() => {
    if (dispatchedRef.current) return;
    dispatchedRef.current = true;

    const errorParam = searchParams.get('error');
    const code = (searchParams.get('code') || '').trim();
    const state = (searchParams.get('state') || '').trim();
    const extensionId = (searchParams.get('extension_id') || '').trim();

    // Remove single-use OAuth code from URL bar & history immediately
    if (typeof window !== 'undefined' && window.history?.replaceState) {
      window.history.replaceState({}, '', '/oauth/callback');
    }

    if (errorParam === 'access_denied') {
      setStatus({ kind: 'cancelled' });
      return;
    }

    if (!code || !state || !EXTENSION_ID_RE.test(extensionId)) {
      setStatus({
        kind: 'error',
        message:
          'Missing or invalid OAuth callback parameters. Start sign-in again from your browser extension.',
      });
      return;
    }

    const runtime = window.chrome?.runtime;
    if (!runtime || typeof runtime.sendMessage !== 'function') {
      setStatus({
        kind: 'error',
        message:
          'ReaderPod Browser Extension was not detected in this browser. Open this link in a browser with the ReaderPod extension enabled and try again.',
      });
      return;
    }

    let settled = false;
    const timer = window.setTimeout(() => {
      if (!settled) {
        settled = true;
        setStatus({
          kind: 'error',
          message:
            'Your browser extension did not respond in time. Confirm the ReaderPod extension is enabled and click Sign In from the extension popup again.',
        });
      }
    }, 6000);

    try {
      runtime.sendMessage(
        extensionId,
        {
          type: 'READERPOD_OAUTH_CALLBACK',
          code,
          state,
        },
        (response: unknown) => {
          if (settled) return;
          settled = true;
          window.clearTimeout(timer);

          const lastErr = window.chrome?.runtime?.lastError;
          if (lastErr) {
            setStatus({
              kind: 'error',
              message:
                lastErr.message ||
                'Could not reach your browser extension. Confirm the ReaderPod extension is installed and try signing in again.',
            });
            return;
          }

          const resObj =
            response && typeof response === 'object'
              ? (response as { ok?: boolean; error?: string })
              : null;

          if (resObj?.ok) {
            setStatus({ kind: 'connected' });
          } else {
            setStatus({
              kind: 'error',
              message:
                resObj?.error ||
                'Authorization could not be completed by the extension. Please try signing in again from the extension popup.',
            });
          }
        },
      );
    } catch {
      if (!settled) {
        settled = true;
        window.clearTimeout(timer);
        setStatus({
          kind: 'error',
          message: 'Unable to communicate with your browser extension.',
        });
      }
    }

    return () => {
      window.clearTimeout(timer);
    };
  }, [searchParams]);

  return (
    <div className="flex min-h-screen flex-col items-center justify-center bg-[var(--bg-sidebar)] px-4 py-12">
      <div className="mb-6">
        <BrandMark />
      </div>

      <div className="rp-card w-full max-w-[430px] p-7 text-center shadow-sm">
        {status.kind === 'connecting' && (
          <div data-testid="oauth-callback-connecting">
            <Loader2 className="mx-auto h-8 w-8 animate-spin text-[var(--text-muted)]" />
            <h1 className="mt-4 text-lg font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Connecting ReaderPod Browser Extension…
            </h1>
            <p className="mt-2 text-xs text-[var(--text-muted)]">
              Completing secure OAuth 2.0 PKCE handoff with your browser extension.
            </p>
          </div>
        )}

        {status.kind === 'connected' && (
          <div data-testid="oauth-callback-connected">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-emerald-50 text-emerald-600 dark:bg-emerald-950/50 dark:text-emerald-400">
              <CheckCircle2 className="h-6 w-6" />
            </div>
            <h1 className="mt-4 text-lg font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Connected to ReaderPod Browser Extension
            </h1>
            <p className="mt-2 text-xs leading-relaxed text-[var(--text-secondary)]">
              You can close this tab and start saving articles or highlighting from your browser.
            </p>
            <div className="mt-6 flex justify-center gap-2.5">
              <Link
                to="/queue"
                className="rounded-full bg-[var(--text-primary)] px-5 py-2 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90"
              >
                Open ReaderPod Queue
              </Link>
            </div>
          </div>
        )}

        {status.kind === 'cancelled' && (
          <div data-testid="oauth-callback-cancelled">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-[var(--bg-subtle)] text-[var(--text-muted)]">
              <AlertCircle className="h-6 w-6" />
            </div>
            <h1 className="mt-4 text-lg font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Authorization Cancelled
            </h1>
            <p className="mt-2 text-xs leading-relaxed text-[var(--text-secondary)]">
              No access was granted to the ReaderPod Browser Extension. You can close this tab or start again from the extension icon anytime.
            </p>
          </div>
        )}

        {status.kind === 'error' && (
          <div role="alert" data-testid="oauth-callback-error">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-red-50 text-red-600 dark:bg-red-950/50 dark:text-red-400">
              <AlertCircle className="h-6 w-6" />
            </div>
            <h1 className="mt-4 text-lg font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Could Not Connect Extension
            </h1>
            <p className="mt-2 text-xs leading-relaxed text-[var(--text-secondary)]">
              {status.message}
            </p>
            <div className="mt-6">
              <Link
                to="/queue"
                className="rounded-full border border-[var(--border-hairline)] px-4 py-2 text-xs font-semibold text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
              >
                Return to ReaderPod
              </Link>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
