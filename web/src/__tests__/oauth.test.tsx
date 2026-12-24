import { describe, expect, it, vi, afterEach, beforeEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { STAGING_WEB_ORIGIN, validateOAuthAuthorizeParams } from '../lib/oauth';
import { OAuthAuthorizePage } from '../pages/OAuthAuthorizePage';
import { OAuthCallbackPage } from '../pages/OAuthCallbackPage';

const mockGetToken = async () => 'test-token';
const mockSignOut = async () => {};
let mockAuthValue = {
  mode: 'local-dev' as const,
  isLoaded: true,
  isSignedIn: true,
  user: {
    id: 'u1',
    email: 'readerpod-brave-qa-1222+clerk_test@example.com',
    fullName: 'ReaderPod QA',
    initials: 'RQ',
  },
  getToken: mockGetToken,
  signOut: mockSignOut,
};

vi.mock('../lib/auth', () => ({
  useReaderPodAuth: () => mockAuthValue,
  ReaderPodSignInBox: () => <div data-testid="mock-sign-in-box" />,
}));

const VALID_CHALLENGE = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';
const VALID_STATE = 'rp_state_0123456789abcdefABCDEF';
const VALID_EXT_ID = 'abcdefghijklmnopabcdefghijklmnop';

function makeValidParams(overrides: Record<string, string | null> = {}): URLSearchParams {
  const base: Record<string, string> = {
    client_id: 'readerpod-chromium',
    response_type: 'code',
    code_challenge: VALID_CHALLENGE,
    code_challenge_method: 'S256',
    state: VALID_STATE,
    scope: 'import:write highlights:read highlights:write',
    redirect_uri: 'https://app.getreaderpod.app/oauth/callback',
    extension_id: VALID_EXT_ID,
  };
  const params = new URLSearchParams();
  for (const [k, v] of Object.entries(base)) {
    if (overrides[k] === null) continue;
    params.set(k, overrides[k] ?? v);
  }
  return params;
}

describe('OAuth 2.0 PKCE query validation & strict environment isolation', () => {
  it('accepts valid production PKCE S256 parameters and rejects staging/wildcard callbacks in production', () => {
    const prodOk = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'https://app.getreaderpod.app/oauth/callback' }),
      'https://app.getreaderpod.app',
    );
    expect(prodOk.ok).toBe(true);

    const stagingRejectedInProd = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: `${STAGING_WEB_ORIGIN}/oauth/callback` }),
      'https://app.getreaderpod.app',
    );
    expect(stagingRejectedInProd.ok).toBe(false);
    if (!stagingRejectedInProd.ok) {
      expect(stagingRejectedInProd.errorCode).toBe('invalid_redirect_uri');
    }

    const stagingRejectedByDefault = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: `${STAGING_WEB_ORIGIN}/oauth/callback` }),
    );
    expect(stagingRejectedByDefault.ok).toBe(false);

    const wildcardRejected = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'https://evil.orvilo-preview.workers.dev/oauth/callback' }),
      'https://app.getreaderpod.app',
    );
    expect(wildcardRejected.ok).toBe(false);
  });

  it('allows exact staging callback ONLY on the staging origin and strictly rejects prod/wildcard/localhost', () => {
    const stagingOk = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: `${STAGING_WEB_ORIGIN}/oauth/callback` }),
      STAGING_WEB_ORIGIN,
    );
    expect(stagingOk.ok).toBe(true);

    const prodRejectedInStaging = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'https://app.getreaderpod.app/oauth/callback' }),
      STAGING_WEB_ORIGIN,
    );
    expect(prodRejectedInStaging.ok).toBe(false);
    if (!prodRejectedInStaging.ok) {
      expect(prodRejectedInStaging.errorCode).toBe('invalid_redirect_uri');
    }

    const otherWorkersRejected = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'https://other-preview.orvilo-preview.workers.dev/oauth/callback' }),
      STAGING_WEB_ORIGIN,
    );
    expect(otherWorkersRejected.ok).toBe(false);

    const localhostRejectedInStaging = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'http://localhost:5173/oauth/callback' }),
      STAGING_WEB_ORIGIN,
    );
    expect(localhostRejectedInStaging.ok).toBe(false);
  });

  it('rejects invalid client_id, non-S256 PKCE, missing state, bad redirect_uri, bad extension_id, and unknown scopes', () => {
    expect(validateOAuthAuthorizeParams(makeValidParams({ client_id: 'evil-client' })).ok).toBe(false);
    expect(validateOAuthAuthorizeParams(makeValidParams({ code_challenge_method: 'plain' })).ok).toBe(false);
    expect(validateOAuthAuthorizeParams(makeValidParams({ state: null })).ok).toBe(false);
    expect(validateOAuthAuthorizeParams(makeValidParams({ state: 'short' })).ok).toBe(false);
    expect(
      validateOAuthAuthorizeParams(makeValidParams({ redirect_uri: 'https://app.getreaderpod.app/other' })).ok,
    ).toBe(false);
    expect(
      validateOAuthAuthorizeParams(
        makeValidParams({ redirect_uri: 'http://localhost:9999/oauth/callback' }),
        'http://localhost:5173',
      ).ok,
    ).toBe(false);
    expect(validateOAuthAuthorizeParams(makeValidParams({ extension_id: 'not-valid-id!' })).ok).toBe(false);
    expect(validateOAuthAuthorizeParams(makeValidParams({ scope: 'import:write admin:all' })).ok).toBe(false);
  });

  it('accepts same-origin localhost callback strictly during local dev', () => {
    const localOk = validateOAuthAuthorizeParams(
      makeValidParams({ redirect_uri: 'http://localhost:5173/oauth/callback' }),
      'http://localhost:5173',
    );
    expect(localOk.ok).toBe(true);
  });
});

describe('OAuthCallbackPage browser-neutral extension handoff', () => {
  afterEach(() => {
    delete window.chrome;
  });

  it('delivers READERPOD_OAUTH_CALLBACK via chrome.runtime.sendMessage with browser-neutral copy and zero manual token UI', async () => {
    const sendMessage = vi.fn((_extId, _msg, cb) => {
      cb({ ok: true });
    });
    window.chrome = { runtime: { sendMessage } };

    render(
      <MemoryRouter
        initialEntries={[
          `/oauth/callback?code=rp_code_xyz&state=${VALID_STATE}&extension_id=${VALID_EXT_ID}`,
        ]}
      >
        <Routes>
          <Route path="/oauth/callback" element={<OAuthCallbackPage />} />
        </Routes>
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect(screen.getByTestId('oauth-callback-connected')).toBeInTheDocument();
    });

    expect(screen.getByText(/Connected to ReaderPod Browser Extension/i)).toBeInTheDocument();
    expect(screen.queryByText(/for Chrome/i)).not.toBeInTheDocument();
    expect(screen.getByTestId('oauth-meta-strip')).toHaveTextContent('ReaderPod · OAuth 2.0 + PKCE');
    expect(sendMessage).toHaveBeenCalledWith(
      VALID_EXT_ID,
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_xyz', state: VALID_STATE },
      expect.any(Function),
    );
    expect(document.querySelectorAll('input, textarea')).toHaveLength(0);
  });

  it('shows browser-neutral error when extension runtime is unavailable', async () => {
    render(
      <MemoryRouter
        initialEntries={[
          `/oauth/callback?code=rp_code_xyz&state=${VALID_STATE}&extension_id=${VALID_EXT_ID}`,
        ]}
      >
        <Routes>
          <Route path="/oauth/callback" element={<OAuthCallbackPage />} />
        </Routes>
      </MemoryRouter>,
    );

    await waitFor(() => {
      expect(screen.getByTestId('oauth-callback-error')).toBeInTheDocument();
    });
    expect(screen.getByText(/ReaderPod Browser Extension was not detected/i)).toBeInTheDocument();
    expect(screen.queryByText(/for Chrome/i)).not.toBeInTheDocument();
    expect(document.querySelectorAll('input, textarea')).toHaveLength(0);
  });
});

describe('OAuthAuthorizePage desktop 2-column consent screen', () => {
  const originalFetch = globalThis.fetch;
  const originalLocation = window.location;

  beforeEach(() => {
    mockAuthValue = {
      mode: 'local-dev' as const,
      isLoaded: true,
      isSignedIn: true,
      user: {
        id: 'u1',
        email: 'readerpod-brave-qa-1222+clerk_test@example.com',
        fullName: 'ReaderPod QA',
        initials: 'RQ',
      },
      getToken: mockGetToken,
      signOut: mockSignOut,
    };
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    Object.defineProperty(window, 'location', {
      configurable: true,
      value: originalLocation,
    });
    vi.restoreAllMocks();
  });

  it('renders 2-column left-aligned consent with truncated single-line email pill, un-boxed scope rows, and quiet footer', () => {
    const query = makeValidParams({
      redirect_uri: `${window.location.origin}/oauth/callback`,
    }).toString();

    render(
      <MemoryRouter initialEntries={[`/oauth/authorize?${query}`]}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    const card = screen.getByTestId('oauth-consent-card');
    expect(card).toBeInTheDocument();
    expect(card.className).toContain('max-w-[820px]');

    // Top context bar + 48px primary brand icon inside card (no external floating BrandMark)
    expect(screen.getByText('Authorize with ReaderPod')).toBeInTheDocument();
    const icons = document.querySelectorAll('img[src="/app-icon.png"]');
    expect(icons).toHaveLength(2);
    expect(card.contains(icons[0])).toBe(true);
    expect(card.contains(icons[1])).toBe(true);

    // 100% left-aligned 2-column split (no text-center anywhere inside consent card)
    expect(card.querySelector('.text-center')).toBeNull();
    expect(card.querySelector('.md\\:grid-cols-12')).not.toBeNull();
    expect(card.querySelector('.md\\:col-span-5')).not.toBeNull();
    expect(card.querySelector('.md\\:col-span-7')).not.toBeNull();

    // Calm authoritative browser-neutral heading + single-line truncated email pill
    expect(
      screen.getByRole('heading', { name: /ReaderPod Extension wants to access your account/i }),
    ).toBeInTheDocument();
    expect(screen.queryByText(/for Chrome/i)).not.toBeInTheDocument();

    const accountLabel = screen.getByTestId('oauth-account-label');
    expect(accountLabel).toHaveTextContent('readerpod-brave-qa-1222+clerk_test@example.com');
    expect(accountLabel).toHaveAttribute('title', 'readerpod-brave-qa-1222+clerk_test@example.com');
    expect(accountLabel.className).toContain('truncate');

    // Un-boxed hairline-divided permission rows directly on card surface (no nested gray box or stray shield icon)
    const scopeList = screen.getByTestId('oauth-scope-list');
    expect(scopeList.className).toContain('divide-y');
    expect(scopeList.className).toContain('border-y');
    expect(scopeList.className).not.toContain('bg-');
    expect(scopeList.className).not.toContain('rounded-');
    expect(scopeList.querySelectorAll('li')).toHaveLength(3);
    expect(card.querySelectorAll('.rp-card')).toHaveLength(0);
    expect(card.querySelector('.lucide-shield-check')).toBeNull();
    expect(screen.getByText('Save web pages & clips')).toBeInTheDocument();
    expect(screen.getByText('Read highlights on saved pages')).toBeInTheDocument();
    expect(screen.getByText('Create & edit highlights')).toBeInTheDocument();

    // Left-aligned PKCE revocation prose + quiet meta footer with Privacy & Terms links
    expect(
      screen.getByText(
        /Protected with OAuth 2\.0 \+ PKCE \(S256\)\. You can review or revoke browser access anytime from your ReaderPod account\./i,
      ),
    ).toBeInTheDocument();
    const metaStrip = screen.getByTestId('oauth-meta-strip');
    expect(metaStrip).toHaveTextContent('ReaderPod · OAuth 2.0 + PKCE');
    expect(screen.getByRole('link', { name: 'Privacy' })).toHaveAttribute(
      'href',
      'https://getreaderpod.app/privacy',
    );
    expect(screen.getByRole('link', { name: 'Terms' })).toHaveAttribute(
      'href',
      'https://getreaderpod.app/terms',
    );

    // Cancel, Authorize, and Switch Account actions
    expect(screen.getByTestId('oauth-cancel-button')).toBeInTheDocument();
    expect(screen.getByTestId('oauth-authorize-button')).toBeInTheDocument();
    expect(screen.getByTestId('oauth-switch-account')).toBeInTheDocument();
  });

  it('allows switching accounts directly from the consent screen without losing PKCE parameters', async () => {
    const user = userEvent.setup();
    const signOutSpy = vi.fn(async () => {});
    mockAuthValue = {
      ...mockAuthValue,
      signOut: signOutSpy,
    };

    const query = makeValidParams({
      redirect_uri: `${window.location.origin}/oauth/callback`,
    }).toString();

    render(
      <MemoryRouter initialEntries={[`/oauth/authorize?${query}`]}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    await user.click(screen.getByTestId('oauth-switch-account'));
    expect(signOutSpy).toHaveBeenCalledOnce();
  });

  it('redirects with error=access_denied on Cancel and redirects with code on Authorize', async () => {
    const user = userEvent.setup();
    const assignMock = vi.fn();
    Object.defineProperty(window, 'location', {
      configurable: true,
      value: {
        ...originalLocation,
        origin: 'http://localhost:5173',
        assign: assignMock,
      },
    });

    globalThis.fetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          code: 'rp_code_ok_123',
          expires_in: 120,
          scopes: ['import:write', 'highlights:read', 'highlights:write'],
        }),
        { status: 201 },
      ),
    );

    const query = makeValidParams({
      redirect_uri: 'http://localhost:5173/oauth/callback',
    }).toString();

    const { unmount } = render(
      <MemoryRouter initialEntries={[`/oauth/authorize?${query}`]}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    await user.click(screen.getByTestId('oauth-cancel-button'));
    expect(assignMock).toHaveBeenCalledTimes(1);
    const cancelUrl = new URL(assignMock.mock.calls[0][0] as string);
    expect(cancelUrl.pathname).toBe('/oauth/callback');
    expect(cancelUrl.searchParams.get('error')).toBe('access_denied');
    expect(cancelUrl.searchParams.get('state')).toBe(VALID_STATE);
    expect(cancelUrl.searchParams.get('extension_id')).toBe(VALID_EXT_ID);

    unmount();
    assignMock.mockClear();

    render(
      <MemoryRouter initialEntries={[`/oauth/authorize?${query}`]}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    await user.click(screen.getByTestId('oauth-authorize-button'));
    await waitFor(() => {
      expect(assignMock).toHaveBeenCalledTimes(1);
    });
    const okUrl = new URL(assignMock.mock.calls[0][0] as string);
    expect(okUrl.pathname).toBe('/oauth/callback');
    expect(okUrl.searchParams.get('code')).toBe('rp_code_ok_123');
    expect(okUrl.searchParams.get('state')).toBe(VALID_STATE);
    expect(okUrl.searchParams.get('extension_id')).toBe(VALID_EXT_ID);
  });

  it('renders left-aligned invalid request state and signed-out sign-in split cleanly', () => {
    const { unmount } = render(
      <MemoryRouter initialEntries={['/oauth/authorize?client_id=wrong']}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    const invalidAlert = screen.getByTestId('oauth-invalid-request');
    expect(invalidAlert).toBeInTheDocument();
    expect(invalidAlert.className).toContain('text-left');
    expect(invalidAlert).toHaveTextContent('invalid_client');
    unmount();

    mockAuthValue = {
      ...mockAuthValue,
      isSignedIn: false,
    };

    const query = makeValidParams({
      redirect_uri: `${window.location.origin}/oauth/callback`,
    }).toString();

    render(
      <MemoryRouter initialEntries={[`/oauth/authorize?${query}`]}>
        <Routes>
          <Route path="/oauth/authorize" element={<OAuthAuthorizePage />} />
        </Routes>
      </MemoryRouter>,
    );

    expect(screen.getByRole('heading', { name: /Sign in to ReaderPod/i })).toBeInTheDocument();
    expect(screen.getByTestId('mock-sign-in-box')).toBeInTheDocument();
  });
});
