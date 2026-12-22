export const OAUTH_CLIENT_ID = 'readerpod-chromium' as const;
export const OAUTH_ALLOWED_SCOPES = [
  'import:write',
  'highlights:read',
  'highlights:write',
] as const;

export type OAuthScope = (typeof OAUTH_ALLOWED_SCOPES)[number];

export const STAGING_WEB_ORIGIN = 'https://readerpod-web-staging.orvilo-preview.workers.dev';

export interface ValidatedOAuthParams {
  client_id: typeof OAUTH_CLIENT_ID;
  response_type: 'code';
  code_challenge: string;
  code_challenge_method: 'S256';
  state: string;
  redirect_uri: string;
  extension_id: string;
  scopes: OAuthScope[];
}

export type OAuthValidationResult =
  | { ok: true; params: ValidatedOAuthParams }
  | { ok: false; errorCode: string; message: string };

const BASE64URL_CHALLENGE_RE = /^[A-Za-z0-9_-]{43,128}$/;
const STATE_RE = /^[A-Za-z0-9._~-]{16,256}$/;
const CHROMIUM_EXTENSION_ID_RE = /^[a-p]{32}$/;

const PRODUCTION_REDIRECT_ORIGINS = new Set([
  'https://app.getreaderpod.app',
  'https://getreaderpod.app',
]);

function isLoopbackOrigin(url: URL): boolean {
  return (
    url.protocol === 'http:' &&
    (url.hostname === 'localhost' || url.hostname === '127.0.0.1')
  );
}

/**
 * Strictly validate OAuth callback redirect_uri with environment isolation:
 * - Staging (`STAGING_WEB_ORIGIN`): ONLY exact `STAGING_WEB_ORIGIN/oauth/callback`
 *   (strictly rejects production origins, any other `*.workers.dev`, and localhost).
 * - Production (`app.getreaderpod.app` / `getreaderpod.app` or unspecified):
 *   ONLY exact production `/oauth/callback` URIs (strictly rejects staging and `*.workers.dev`).
 * - Local loopback (`http://localhost:<port>` or `http://127.0.0.1:<port>`):
 *   ONLY exact same-origin loopback `/oauth/callback`.
 */
export function isAllowedOAuthRedirectUri(
  rawUri: string,
  currentOrigin?: string,
): boolean {
  let parsed: URL;
  try {
    parsed = new URL(rawUri);
  } catch {
    return false;
  }

  if (parsed.pathname !== '/oauth/callback') {
    return false;
  }

  if (parsed.search || parsed.hash) {
    return false;
  }

  if (currentOrigin) {
    let cur: URL;
    try {
      cur = new URL(currentOrigin);
    } catch {
      return false;
    }

    if (cur.origin === STAGING_WEB_ORIGIN) {
      return parsed.origin === STAGING_WEB_ORIGIN;
    }

    if (PRODUCTION_REDIRECT_ORIGINS.has(cur.origin)) {
      return PRODUCTION_REDIRECT_ORIGINS.has(parsed.origin);
    }

    if (isLoopbackOrigin(cur)) {
      return isLoopbackOrigin(parsed) && parsed.origin === cur.origin;
    }

    // Any unknown origin (including arbitrary *.workers.dev previews) fails closed
    return false;
  }

  // Default when currentOrigin is omitted: production allowlist only (never staging or wildcards)
  return PRODUCTION_REDIRECT_ORIGINS.has(parsed.origin);
}

export function validateOAuthAuthorizeParams(
  searchParams: URLSearchParams,
  currentOrigin?: string,
): OAuthValidationResult {
  const clientId = (searchParams.get('client_id') || '').trim();
  if (clientId !== OAUTH_CLIENT_ID) {
    return {
      ok: false,
      errorCode: 'invalid_client',
      message: `Unsupported OAuth client_id. Expected "${OAUTH_CLIENT_ID}".`,
    };
  }

  const responseType = (searchParams.get('response_type') || '').trim();
  if (responseType !== 'code') {
    return {
      ok: false,
      errorCode: 'unsupported_response_type',
      message: 'Only OAuth 2.0 Authorization Code flow (response_type=code) is supported.',
    };
  }

  const method = (searchParams.get('code_challenge_method') || '').trim();
  if (method !== 'S256') {
    return {
      ok: false,
      errorCode: 'invalid_request',
      message: 'PKCE code_challenge_method must be "S256".',
    };
  }

  const challenge = (searchParams.get('code_challenge') || '').trim();
  if (!BASE64URL_CHALLENGE_RE.test(challenge)) {
    return {
      ok: false,
      errorCode: 'invalid_request',
      message: 'Missing or invalid PKCE code_challenge (43–128 base64url characters required).',
    };
  }

  const state = (searchParams.get('state') || '').trim();
  if (!STATE_RE.test(state)) {
    return {
      ok: false,
      errorCode: 'invalid_request',
      message: 'Missing or invalid OAuth state parameter.',
    };
  }

  const redirectUri = (searchParams.get('redirect_uri') || '').trim();
  if (!redirectUri || !isAllowedOAuthRedirectUri(redirectUri, currentOrigin)) {
    return {
      ok: false,
      errorCode: 'invalid_redirect_uri',
      message: 'The requested redirect_uri is not on the ReaderPod callback allowlist.',
    };
  }

  const extensionId = (searchParams.get('extension_id') || '').trim();
  if (!CHROMIUM_EXTENSION_ID_RE.test(extensionId)) {
    return {
      ok: false,
      errorCode: 'invalid_extension_id',
      message: 'Missing or invalid browser extension identifier.',
    };
  }

  const rawScope = (searchParams.get('scope') || '').trim();
  let scopes: OAuthScope[];
  if (!rawScope) {
    scopes = [...OAUTH_ALLOWED_SCOPES];
  } else {
    const requested = rawScope.split(/[\s+]+/).filter(Boolean);
    const allowedSet = new Set<string>(OAUTH_ALLOWED_SCOPES);
    const invalid = requested.filter((s) => !allowedSet.has(s));
    if (requested.length === 0 || invalid.length > 0) {
      return {
        ok: false,
        errorCode: 'invalid_scope',
        message: `Unsupported OAuth scope requested: ${invalid.join(', ') || '(empty)'}.`,
      };
    }
    scopes = Array.from(new Set(requested)) as OAuthScope[];
  }

  return {
    ok: true,
    params: {
      client_id: OAUTH_CLIENT_ID,
      response_type: 'code',
      code_challenge: challenge,
      code_challenge_method: 'S256',
      state,
      redirect_uri: redirectUri,
      extension_id: extensionId,
      scopes,
    },
  };
}

export interface ScopeDescriptor {
  scope: OAuthScope;
  title: string;
  description: string;
}

export const OAUTH_SCOPE_DESCRIPTORS: Record<OAuthScope, ScopeDescriptor> = {
  'import:write': {
    scope: 'import:write',
    title: 'Save web pages & clips',
    description: 'Save links and authorized page snapshots directly to your ReaderPod queue.',
  },
  'highlights:read': {
    scope: 'highlights:read',
    title: 'Read highlights on saved pages',
    description: 'Check saved status and restore your ReaderPod highlights when revisiting pages.',
  },
  'highlights:write': {
    scope: 'highlights:write',
    title: 'Create & edit highlights',
    description: 'Highlight passages and attach notes directly while browsing the web.',
  },
};
