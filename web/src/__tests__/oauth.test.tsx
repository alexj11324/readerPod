import { describe, expect, it, vi, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { STAGING_WEB_ORIGIN, validateOAuthAuthorizeParams } from '../lib/oauth';
import { OAuthAuthorizePage } from '../pages/OAuthAuthorizePage';
import { OAuthCallbackPage } from '../pages/OAuthCallbackPage';

const mockGetToken = async () => 'test-token';
const mockSignOut = async () => {};
const mockAuthValue = {
  mode: 'local-dev' as const,
  isLoaded: true,
  isSignedIn: true,
  user: { id: 'u1', email: 'alex@getreaderpod.app', fullName: 'Alex Jiang', initials: 'AJ' },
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

describe('OAuthAuthorizePage consent screen', () => {
  it('renders a single official app icon, unified hairline permission list, and browser-neutral copy', () => {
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

    // Single official ReaderPod app icon (no duplicate floating BrandMark)
    const icons = document.querySelectorAll('img[src="/app-icon.png"]');
    expect(icons).toHaveLength(1);
    expect(card.contains(icons[0])).toBe(true);

    // Clean identity header & browser-neutral title
    expect(screen.getByRole('heading', { name: /Authorize ReaderPod Browser Extension/i })).toBeInTheDocument();
    expect(screen.getByText('alex@getreaderpod.app')).toBeInTheDocument();
    expect(screen.queryByText(/for Chrome/i)).not.toBeInTheDocument();

    // Single unified hairline permission list (3 scopes, no nested .rp-card boxes or puzzle/sparkles icons)
    const items = card.querySelectorAll('ul > li');
    expect(items).toHaveLength(3);
    expect(card.querySelectorAll('.rp-card')).toHaveLength(0);
    expect(card.querySelector('.lucide-puzzle')).toBeNull();
    expect(card.querySelector('.lucide-sparkles')).toBeNull();
    expect(screen.getByText('Save web pages & clips')).toBeInTheDocument();
    expect(screen.getByText('Read highlights on saved pages')).toBeInTheDocument();
    expect(screen.getByText('Create & edit highlights')).toBeInTheDocument();

    // Cancel & Authorize actions
    expect(screen.getByTestId('oauth-cancel-button')).toBeInTheDocument();
    expect(screen.getByTestId('oauth-authorize-button')).toBeInTheDocument();
  });
});
