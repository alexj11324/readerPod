import { exchangeOAuthCode, type ApiClientDeps } from './api';
import {
  getOAuthRedirectUri,
  getWebAppOrigin,
  OAUTH_SCOPES,
  OAUTH_SESSION_TTL_MS,
} from './config';
import {
  buildAuthorizeUrl,
  computeCodeChallengeS256,
  constantTimeEqual,
  generateCodeVerifier,
  generateOAuthState,
} from './pkce';
import { authSessionStorage, pendingOAuthStorage } from './storage';
import type { OAuthCallbackMessage, StoredAuthSession } from './types';

export interface StartOAuthResult {
  authorizeUrl: string;
  state: string;
}

export async function createOAuthAuthorizationRequest(
  extensionId: string,
  options?: { webAppOrigin?: string; now?: number },
): Promise<StartOAuthResult> {
  const webAppOrigin = options?.webAppOrigin
    ? new URL(options.webAppOrigin).origin
    : getWebAppOrigin();
  const redirectUri = `${webAppOrigin}/oauth/callback`;
  const state = generateOAuthState();
  const codeVerifier = generateCodeVerifier();
  const codeChallenge = await computeCodeChallengeS256(codeVerifier);

  await pendingOAuthStorage.setValue({
    state,
    code_verifier: codeVerifier,
    redirect_uri: redirectUri,
    created_at: options?.now ?? Date.now(),
  });

  const authorizeUrl = buildAuthorizeUrl({
    webAppOrigin,
    extensionId,
    state,
    codeChallenge,
    redirectUri,
    scopes: OAUTH_SCOPES,
  });

  return { authorizeUrl, state };
}

export interface ExternalMessageSender {
  origin?: string;
  url?: string;
}

export interface OAuthCallbackResponse {
  ok: boolean;
  error?: string;
  user_email?: string;
}

function resolveSenderOrigin(sender: ExternalMessageSender): string | null {
  if (typeof sender.origin === 'string' && sender.origin.length > 0) {
    try {
      return new URL(sender.origin).origin;
    } catch {
      return null;
    }
  }
  if (typeof sender.url === 'string' && sender.url.length > 0) {
    try {
      return new URL(sender.url).origin;
    } catch {
      return null;
    }
  }
  return null;
}

function isValidCallbackMessage(msg: unknown): msg is OAuthCallbackMessage {
  if (!msg || typeof msg !== 'object') return false;
  const candidate = msg as Record<string, unknown>;
  return (
    candidate.type === 'READERPOD_OAUTH_CALLBACK' &&
    typeof candidate.code === 'string' &&
    candidate.code.trim().length > 0 &&
    typeof candidate.state === 'string' &&
    candidate.state.trim().length > 0
  );
}

/**
 * Strictly validate an external OAuth callback from the ReaderPod Web App,
 * consume single-use session PKCE state, exchange authorization code for a
 * revocable BrowserExtensionToken, and persist it into locked local storage.
 */
export async function handleExternalOAuthCallback(
  message: unknown,
  sender: ExternalMessageSender,
  options?: {
    expectedWebAppOrigin?: string;
    now?: number;
    apiDeps?: ApiClientDeps;
  },
): Promise<OAuthCallbackResponse> {
  const expectedOrigin = options?.expectedWebAppOrigin
    ? new URL(options.expectedWebAppOrigin).origin
    : getWebAppOrigin();
  const senderOrigin = resolveSenderOrigin(sender);

  if (!senderOrigin || senderOrigin !== expectedOrigin) {
    return { ok: false, error: 'untrusted_origin' };
  }

  if (!isValidCallbackMessage(message)) {
    return { ok: false, error: 'invalid_message' };
  }

  const pending = await pendingOAuthStorage.getValue();
  // Always delete pending session entry immediately so state is strictly single-use
  await pendingOAuthStorage.setValue(null);

  if (!pending) {
    return { ok: false, error: 'missing_oauth_session' };
  }

  const now = options?.now ?? Date.now();
  if (now - pending.created_at > OAUTH_SESSION_TTL_MS || now < pending.created_at - 60_000) {
    return { ok: false, error: 'oauth_session_expired' };
  }

  if (!constantTimeEqual(pending.state, message.state)) {
    return { ok: false, error: 'state_mismatch' };
  }

  try {
    const tokenRes = await exchangeOAuthCode(
      {
        code: message.code.trim(),
        codeVerifier: pending.code_verifier,
        redirectUri: pending.redirect_uri || getOAuthRedirectUri(),
      },
      options?.apiDeps,
    );

    if (!tokenRes.access_token || typeof tokenRes.access_token !== 'string') {
      return { ok: false, error: 'invalid_token_response' };
    }

    const email =
      tokenRes.user?.email ??
      tokenRes.user_email ??
      '';

    const scopes =
      Array.isArray(tokenRes.scopes) && tokenRes.scopes.length > 0
        ? tokenRes.scopes
        : Array.isArray(tokenRes.token_info?.scopes) && tokenRes.token_info.scopes.length > 0
          ? tokenRes.token_info.scopes
          : [...OAUTH_SCOPES];

    const session: StoredAuthSession = {
      access_token: tokenRes.access_token,
      scopes,
      token_info: tokenRes.token_info ?? null,
      user_email: email,
      connected_at: now,
    };

    await authSessionStorage.setValue(session);
    return { ok: true, user_email: email };
  } catch (err) {
    return {
      ok: false,
      error: err instanceof Error ? err.message : 'token_exchange_failed',
    };
  }
}
