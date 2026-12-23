import { useMemo, useState } from 'react';
import { useLocation, useSearchParams } from 'react-router-dom';
import {
  AlertCircle,
  BookOpen,
  Bookmark,
  Highlighter,
  Loader2,
} from 'lucide-react';
import { OAuthCardShell } from '../components/OAuthCardShell';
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

  const accountLabel = (user?.email || user?.fullName || 'ReaderPod Account').trim();
  const accountInitial = (
    Array.from(user?.initials?.trim() || '')[0] ||
    Array.from(accountLabel)[0] ||
    'R'
  ).toUpperCase();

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
    <div className="grid grid-cols-1 gap-6 p-5 text-left sm:gap-8 sm:p-9 md:grid-cols-12 md:gap-10">
      {/* Left Column: Identity & Single-Line Account Pill */}
      <div className="min-w-0 md:col-span-5">
        <img
          src="/app-icon.png"
          alt="ReaderPod"
          width={48}
          height={48}
          className="h-11 w-11 rounded-[11px] object-cover ring-1 ring-black/8 sm:h-12 sm:w-12 sm:rounded-[12px] dark:ring-white/12"
        />

        <h1 className="mt-4 text-balance text-[22px] font-semibold leading-[1.18] tracking-[-0.025em] text-[var(--text-primary)] sm:mt-5 sm:text-[26px]">
          ReaderPod Extension wants to access your account
        </h1>

        <div
          data-testid="oauth-account-pill"
          className="mt-4 inline-flex max-w-full min-w-0 items-center gap-2 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 py-1 pl-1.5 pr-3 sm:mt-5"
        >
          <span
            aria-hidden="true"
            className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-[var(--text-primary)] text-[10px] font-semibold text-[var(--bg-canvas)] select-none"
          >
            {accountInitial}
          </span>
          <span
            data-testid="oauth-account-label"
            className="min-w-0 truncate text-[12.5px] font-medium text-[var(--text-primary)]"
            title={accountLabel}
          >
            {accountLabel}
          </span>
        </div>
      </div>

      {/* Right Column: Un-boxed Permissions, Revocation Prose & Actions */}
      <div className="min-w-0 md:col-span-7">
        <h2 className="text-[13.5px] font-semibold text-[var(--text-primary)]">
          This extension will be able to
        </h2>

        <ul
          data-testid="oauth-scope-list"
          className="mt-3 divide-y divide-[var(--border-hairline)] border-y border-[var(--border-hairline)]"
        >
          {params.scopes.map((scope) => {
            const descriptor = OAUTH_SCOPE_DESCRIPTORS[scope];
            const Icon = SCOPE_ICON[scope];
            return (
              <li key={scope} className="flex items-start gap-3.5 py-3 sm:py-3.5">
                <Icon
                  aria-hidden="true"
                  className="mt-0.5 h-4 w-4 shrink-0 text-[var(--text-secondary)]"
                />
                <div className="min-w-0">
                  <div className="text-[13.5px] font-medium text-[var(--text-primary)]">
                    {descriptor.title}
                  </div>
                  <p className="mt-0.5 text-pretty text-[12.5px] leading-[1.5] text-[var(--text-muted)]">
                    {descriptor.description}
                  </p>
                </div>
              </li>
            );
          })}
        </ul>

        <p className="mt-4 text-pretty text-[12.5px] leading-[1.6] text-[var(--text-muted)] sm:mt-5">
          Protected with OAuth 2.0 + PKCE (S256). You can review or revoke browser access anytime from your ReaderPod account.
        </p>

        {submitError && (
          <p
            role="alert"
            className="mt-4 rounded-xl border border-red-200/80 bg-red-50/80 px-3.5 py-2.5 text-left text-[12.5px] font-medium leading-relaxed text-red-700 dark:border-red-900/60 dark:bg-red-950/50 dark:text-red-300"
          >
            {submitError}
          </p>
        )}

        <div className="mt-5 flex flex-col-reverse gap-2 sm:mt-7 sm:flex-row sm:items-center sm:justify-end sm:gap-3">
          <button
            type="button"
            onClick={handleCancel}
            disabled={authorizing}
            data-testid="oauth-cancel-button"
            className="inline-flex h-10 min-w-[108px] items-center justify-center rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] px-6 text-[13.5px] font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="button"
            onClick={() => void handleAuthorize()}
            disabled={authorizing}
            data-testid="oauth-authorize-button"
            className="inline-flex h-10 min-w-[124px] items-center justify-center gap-2 rounded-full bg-[var(--text-primary)] px-7 text-[13.5px] font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90 disabled:opacity-50 active:scale-[0.98]"
          >
            {authorizing && <Loader2 className="h-4 w-4 animate-spin" />}
            Authorize
          </button>
        </div>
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
        <OAuthCardShell maxWidthClass="max-w-[820px]" cardTestId="oauth-consent-card">
          <ConsentStep params={validation.params} />
        </OAuthCardShell>
      </ProductAccountGate>
    );
  }

  if (!validation.ok) {
    return (
      <OAuthCardShell maxWidthClass="max-w-[520px]">
        <div role="alert" data-testid="oauth-invalid-request" className="p-7 text-left sm:p-9">
          <div className="flex h-10 w-10 items-center justify-center rounded-full bg-red-50 text-red-600 dark:bg-red-950/50 dark:text-red-400">
            <AlertCircle className="h-5 w-5" />
          </div>
          <h1 className="mt-5 text-[22px] font-semibold leading-[1.2] tracking-[-0.02em] text-[var(--text-primary)]">
            Invalid Authorization Request
          </h1>
          <p className="mt-2.5 text-[13.5px] leading-[1.6] text-[var(--text-secondary)]">
            {validation.message}
          </p>
          <p className="mt-5 border-t border-[var(--border-hairline)] pt-4 text-[12px] text-[var(--text-faint)]">
            Error code: <code className="font-code text-[var(--text-muted)]">{validation.errorCode}</code>
          </p>
        </div>
      </OAuthCardShell>
    );
  }

  if (!isLoaded) {
    return (
      <OAuthCardShell maxWidthClass="max-w-[520px]">
        <div className="flex items-center gap-3 p-7 text-left sm:p-9">
          <Loader2 className="h-5 w-5 shrink-0 animate-spin text-[var(--text-muted)]" />
          <p className="text-[13.5px] font-medium text-[var(--text-secondary)]">
            Checking your ReaderPod session…
          </p>
        </div>
      </OAuthCardShell>
    );
  }

  return (
    <OAuthCardShell maxWidthClass="max-w-[820px]">
      <div className="grid grid-cols-1 gap-8 p-7 text-left sm:p-9 md:grid-cols-12 md:gap-10">
        <div className="min-w-0 md:col-span-5">
          <img
            src="/app-icon.png"
            alt="ReaderPod"
            width={48}
            height={48}
            className="h-12 w-12 rounded-[12px] object-cover ring-1 ring-black/8 dark:ring-white/12"
          />
          <h1 className="mt-5 text-balance text-[26px] font-semibold leading-[1.18] tracking-[-0.025em] text-[var(--text-primary)]">
            Sign in to ReaderPod
          </h1>
          <p className="mt-3 text-[13.5px] leading-[1.6] text-[var(--text-muted)]">
            Sign in to connect the ReaderPod Extension to your library.
          </p>
        </div>
        <div className="min-w-0 md:col-span-7">
          <ReaderPodSignInBox redirectUrl={redirectBackUrl} />
        </div>
      </div>
    </OAuthCardShell>
  );
}
