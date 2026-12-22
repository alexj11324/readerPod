import { useMemo, useState } from 'react';
import { useLocation, useSearchParams } from 'react-router-dom';
import {
  AlertCircle,
  BookOpen,
  Bookmark,
  Highlighter,
  Loader2,
  ShieldCheck,
} from 'lucide-react';
import { ProductAccountGate } from '../lib/ProductAccountGate';
import { ReaderPodSignInBox, useReaderPodAuth } from '../lib/auth';
import {
  OAUTH_SCOPE_DESCRIPTORS,
  validateOAuthAuthorizeParams,
  type OAuthScope,
  type ValidatedOAuthParams,
} from '../lib/oauth';
import { useApi } from '../lib/useApi';

const SCOPE_ICON: Record<OAuthScope, typeof Bookmark> = {
  'import:write': Bookmark,
  'highlights:read': BookOpen,
  'highlights:write': Highlighter,
};

function ConsentStep({ params }: { params: ValidatedOAuthParams }) {
  const { user } = useReaderPodAuth();
  const api = useApi();
  const [authorizing, setAuthorizing] = useState(false);
  const [submitError, setSubmitError] = useState<string | null>(null);

  async function handleAuthorize() {
    if (authorizing) return;
    setAuthorizing(true);
    setSubmitError(null);

    try {
      const res = await api.authorizeExtensionOAuth({
        client_id: params.client_id,
        redirect_uri: params.redirect_uri,
        code_challenge: params.code_challenge,
        code_challenge_method: params.code_challenge_method,
        scopes: params.scopes,
        browser: 'chrome',
        label: 'ReaderPod Browser Extension',
      });

      const callbackUrl = new URL(params.redirect_uri);
      callbackUrl.searchParams.set('code', res.code);
      callbackUrl.searchParams.set('state', params.state);
      callbackUrl.searchParams.set('extension_id', params.extension_id);

      window.location.assign(callbackUrl.toString());
    } catch (err) {
      setSubmitError(
        err instanceof Error
          ? err.message
          : 'Could not complete authorization. Please try again.',
      );
      setAuthorizing(false);
    }
  }

  function handleCancel() {
    const callbackUrl = new URL(params.redirect_uri);
    callbackUrl.searchParams.set('error', 'access_denied');
    callbackUrl.searchParams.set('state', params.state);
    callbackUrl.searchParams.set('extension_id', params.extension_id);
    window.location.assign(callbackUrl.toString());
  }

  return (
    <div data-testid="oauth-consent-card">
      {/* Single Clean Centered Identity Header */}
      <div className="flex flex-col items-center text-center">
        <img
          src="/app-icon.png"
          alt="ReaderPod"
          width={52}
          height={52}
          className="h-[52px] w-[52px] rounded-[13px] object-cover shadow-xs ring-1 ring-black/10 dark:ring-white/15"
        />
        <h1 className="mt-4 text-[19px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
          Authorize ReaderPod Browser Extension
        </h1>
        <p className="mt-1 text-[13px] text-[var(--text-muted)]">
          Signed in as{' '}
          <span className="font-medium text-[var(--text-primary)]">
            {user?.email || user?.fullName}
          </span>
        </p>
      </div>

      {/* Unified Hairline-Separated Permission List */}
      <div className="mt-6">
        <div className="text-[12px] font-medium text-[var(--text-muted)]">
          This extension will be able to:
        </div>
        <ul className="mt-2.5 divide-y divide-[var(--border-hairline)] rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/55 px-4">
          {params.scopes.map((scope) => {
            const descriptor = OAUTH_SCOPE_DESCRIPTORS[scope];
            const Icon = SCOPE_ICON[scope];
            return (
              <li key={scope} className="flex items-start gap-3 py-3">
                <Icon className="mt-0.5 h-4 w-4 shrink-0 text-[var(--text-secondary)]" />
                <div className="min-w-0">
                  <div className="text-[13.5px] font-medium text-[var(--text-primary)]">
                    {descriptor.title}
                  </div>
                  <p className="mt-0.5 text-[12px] leading-relaxed text-[var(--text-muted)]">
                    {descriptor.description}
                  </p>
                </div>
              </li>
            );
          })}
        </ul>
      </div>

      {/* Quiet Security Notice */}
      <div className="mt-5 flex items-center justify-center gap-1.5 text-center text-[12px] text-[var(--text-muted)]">
        <ShieldCheck className="h-3.5 w-3.5 shrink-0 text-[var(--text-muted)]" />
        <span>Secured with OAuth 2.0 + PKCE (S256). You can revoke access anytime.</span>
      </div>

      {submitError && (
        <p
          role="alert"
          className="mt-4 rounded-xl bg-red-50 px-3 py-2 text-xs font-medium text-red-700 dark:bg-red-950/50 dark:text-red-300"
        >
          {submitError}
        </p>
      )}

      {/* Equal-Width Action Buttons */}
      <div className="mt-6 flex items-center gap-2.5">
        <button
          type="button"
          onClick={handleCancel}
          disabled={authorizing}
          data-testid="oauth-cancel-button"
          className="flex h-10 flex-1 items-center justify-center rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-card)] px-4 text-sm font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] disabled:opacity-50"
        >
          Cancel
        </button>
        <button
          type="button"
          onClick={() => void handleAuthorize()}
          disabled={authorizing}
          data-testid="oauth-authorize-button"
          className="inline-flex h-10 flex-1 items-center justify-center gap-2 rounded-xl bg-[var(--text-primary)] px-4 text-sm font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90 disabled:opacity-50 active:scale-[0.98]"
        >
          {authorizing && <Loader2 className="h-4 w-4 animate-spin" />}
          Authorize
        </button>
      </div>
    </div>
  );
}

/**
 * Pure OAuth 2.0 + PKCE (`S256`) Authorization Consent Page (`/oauth/authorize`).
 * Strictly validates PKCE parameters, enforces ProductAccountGate for signed-in Clerk
 * sessions, uses 100% browser-neutral copy, and NEVER renders manual token paste UI.
 */
export function OAuthAuthorizePage() {
  const [searchParams] = useSearchParams();
  const location = useLocation();
  const { isLoaded, isSignedIn } = useReaderPodAuth();

  const currentOrigin = typeof window !== 'undefined' ? window.location.origin : undefined;

  const validation = useMemo(
    () => validateOAuthAuthorizeParams(searchParams, currentOrigin),
    [searchParams, currentOrigin],
  );

  const redirectBackUrl = `${location.pathname}${location.search}`;

  if (validation.ok && isLoaded && isSignedIn) {
    return (
      <ProductAccountGate>
        <div className="flex min-h-screen flex-col items-center justify-center bg-[var(--bg-sidebar)] px-4 py-12">
          <div className="rp-card w-full max-w-[440px] p-6 shadow-xs sm:p-7">
            <ConsentStep params={validation.params} />
          </div>
        </div>
      </ProductAccountGate>
    );
  }

  return (
    <div className="flex min-h-screen flex-col items-center justify-center bg-[var(--bg-sidebar)] px-4 py-12">
      <div className="rp-card w-full max-w-[440px] p-6 shadow-xs sm:p-7">
        {!validation.ok ? (
          <div role="alert" data-testid="oauth-invalid-request" className="text-center">
            <div className="mx-auto flex h-11 w-11 items-center justify-center rounded-full bg-red-50 text-red-600 dark:bg-red-950/50 dark:text-red-400">
              <AlertCircle className="h-5 w-5" />
            </div>
            <h1 className="mt-4 text-lg font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Invalid Authorization Request
            </h1>
            <p className="mt-2 text-xs leading-relaxed text-[var(--text-secondary)]">
              {validation.message}
            </p>
            <p className="mt-3 text-[11px] text-[var(--text-faint)]">
              Error code: <code className="font-code">{validation.errorCode}</code>
            </p>
          </div>
        ) : !isLoaded ? (
          <div className="flex flex-col items-center py-8">
            <Loader2 className="h-6 w-6 animate-spin text-[var(--text-muted)]" />
            <p className="mt-3 text-xs text-[var(--text-muted)]">Checking your ReaderPod session…</p>
          </div>
        ) : (
          <div>
            <div className="mb-5 flex flex-col items-center text-center">
              <img
                src="/app-icon.png"
                alt="ReaderPod"
                width={48}
                height={48}
                className="h-12 w-12 rounded-xl object-cover shadow-xs ring-1 ring-black/10 dark:ring-white/15"
              />
              <h1 className="mt-4 text-[19px] font-semibold tracking-[-0.02em] text-[var(--text-primary)]">
                Sign in to ReaderPod
              </h1>
              <p className="mt-1 text-xs text-[var(--text-muted)]">
                Sign in to connect the ReaderPod Browser Extension to your library.
              </p>
            </div>
            <ReaderPodSignInBox redirectUrl={redirectBackUrl} />
          </div>
        )}
      </div>
    </div>
  );
}
