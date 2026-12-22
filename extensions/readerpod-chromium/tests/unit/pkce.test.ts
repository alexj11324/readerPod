import { describe, expect, it } from 'vitest';
import {
  buildAuthorizeUrl,
  computeCodeChallengeS256,
  constantTimeEqual,
  generateCodeVerifier,
  generateOAuthState,
} from '../../lib/pkce';

describe('PKCE & OAuth helpers', () => {
  it('generates cryptographic 32-byte state and 64-byte RFC 7636 code_verifier', () => {
    const state1 = generateOAuthState();
    const state2 = generateOAuthState();
    expect(state1).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(state1).not.toBe(state2);

    const verifier = generateCodeVerifier();
    expect(verifier).toMatch(/^[A-Za-z0-9_-]{86}$/);
    expect(verifier.length).toBeGreaterThanOrEqual(43);
    expect(verifier.length).toBeLessThanOrEqual(128);
  });

  it('computes exact RFC 7636 Appendix B S256 code_challenge', async () => {
    // Official RFC 7636 Appendix B test vector
    const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
    const challenge = await computeCodeChallengeS256(verifier);
    expect(challenge).toBe('E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
  });

  it('performs constant-time equality accurately', () => {
    expect(constantTimeEqual('abc123XYZ', 'abc123XYZ')).toBe(true);
    expect(constantTimeEqual('abc123XYZ', 'abc123XYz')).toBe(false);
    expect(constantTimeEqual('short', 'longer-string')).toBe(false);
    expect(constantTimeEqual('', '')).toBe(true);
    expect(constantTimeEqual('中文状态', '中文状态')).toBe(true);
    expect(constantTimeEqual('中文状态', '中文错误')).toBe(false);
  });

  it('builds the exact ReaderPod OAuth authorize URL', () => {
    const url = buildAuthorizeUrl({
      webAppOrigin: 'https://app.getreaderpod.app',
      extensionId: 'abcdefghijklmnopabcdefghijklmnop',
      state: 'state_token_123',
      codeChallenge: 'challenge_token_456',
      redirectUri: 'https://app.getreaderpod.app/oauth/callback',
    });

    expect(url).toContain('https://app.getreaderpod.app/oauth/authorize?');
    expect(url).toContain('client_id=readerpod-chromium');
    expect(url).toContain('response_type=code');
    expect(url).toContain('code_challenge=challenge_token_456');
    expect(url).toContain('code_challenge_method=S256');
    expect(url).toContain('state=state_token_123');
    expect(url).toContain(
      'scope=import%3Awrite+highlights%3Aread+highlights%3Awrite',
    );
    expect(url).toContain(
      `redirect_uri=${encodeURIComponent('https://app.getreaderpod.app/oauth/callback')}`,
    );
    expect(url).toContain('extension_id=abcdefghijklmnopabcdefghijklmnop');
  });
});
