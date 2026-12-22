import { OAUTH_CLIENT_ID, OAUTH_SCOPES } from './config';

export function toBase64Url(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i] ?? 0);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

export function generateRandomBase64Url(byteLength: number): string {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  return toBase64Url(bytes);
}

/** 32 cryptographic random bytes encoded as base64url (43 chars). */
export function generateOAuthState(): string {
  return generateRandomBase64Url(32);
}

/** 64 cryptographic random bytes encoded as base64url (86 chars, RFC 7636 valid 43-128). */
export function generateCodeVerifier(): string {
  return generateRandomBase64Url(64);
}

/** RFC 7636 S256 code challenge: BASE64URL(SHA256(ASCII(code_verifier))). */
export async function computeCodeChallengeS256(codeVerifier: string): Promise<string> {
  const data = new TextEncoder().encode(codeVerifier);
  const digest = await crypto.subtle.digest('SHA-256', data);
  return toBase64Url(new Uint8Array(digest));
}

/** Constant-time equality over UTF-8 byte sequences to prevent timing leaks on state check. */
export function constantTimeEqual(a: string, b: string): boolean {
  const bytesA = new TextEncoder().encode(a);
  const bytesB = new TextEncoder().encode(b);
  const maxLen = Math.max(bytesA.length, bytesB.length);
  let diff = bytesA.length ^ bytesB.length;
  for (let i = 0; i < maxLen; i += 1) {
    const va = bytesA[i] ?? 0;
    const vb = bytesB[i] ?? 0;
    diff |= va ^ vb;
  }
  return diff === 0;
}

export interface BuildAuthorizeUrlParams {
  webAppOrigin: string;
  extensionId: string;
  state: string;
  codeChallenge: string;
  redirectUri: string;
  scopes?: readonly string[];
}

export function buildAuthorizeUrl(params: BuildAuthorizeUrlParams): string {
  const origin = new URL(params.webAppOrigin).origin;
  const scopes = params.scopes ?? OAUTH_SCOPES;
  const scopeValue = scopes.map((s) => encodeURIComponent(s)).join('+');

  const queryParts = [
    `client_id=${encodeURIComponent(OAUTH_CLIENT_ID)}`,
    'response_type=code',
    `code_challenge=${encodeURIComponent(params.codeChallenge)}`,
    'code_challenge_method=S256',
    `state=${encodeURIComponent(params.state)}`,
    `scope=${scopeValue}`,
    `redirect_uri=${encodeURIComponent(params.redirectUri)}`,
    `extension_id=${encodeURIComponent(params.extensionId)}`,
  ];

  return `${origin}/oauth/authorize?${queryParts.join('&')}`;
}
