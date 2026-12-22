import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fakeBrowser } from 'wxt/testing/fake-browser';
import { updateExtensionLibraryItem } from '../../lib/api';
import {
  createOAuthAuthorizationRequest,
  handleExternalOAuthCallback,
} from '../../lib/oauth';
import { computeCodeChallengeS256 } from '../../lib/pkce';
import { enqueueRetryItem, flushRetryQueue } from '../../lib/retry-queue';
import {
  authSessionStorage,
  hardenLocalStorageAccess,
  pendingOAuthStorage,
  retryQueueStorage,
} from '../../lib/storage';

describe('OAuth 2.0 + PKCE callback security & offline retry queue', () => {
  beforeEach(() => {
    fakeBrowser.reset();
  });

  it('locks chrome.storage.local to TRUSTED_CONTEXTS on startup', async () => {
    const setAccessLevel = vi.fn().mockResolvedValue(undefined);
    (globalThis as unknown as { chrome: unknown }).chrome = {
      storage: {
        local: { setAccessLevel },
      },
    };

    await hardenLocalStorageAccess();
    expect(setAccessLevel).toHaveBeenCalledWith({
      accessLevel: 'TRUSTED_CONTEXTS',
    });
  });

  it('completes OAuth PKCE S256 handoff, rejects untrusted origin, bad state, expiry, and replay', async () => {
    const origin = 'https://app.getreaderpod.app';
    const { authorizeUrl, state } = await createOAuthAuthorizationRequest('ext-id-123', {
      webAppOrigin: origin,
      now: 1_000_000,
    });

    const pending = await pendingOAuthStorage.getValue();
    expect(pending).not.toBeNull();
    const expectedChallenge = await computeCodeChallengeS256(pending!.code_verifier);
    expect(authorizeUrl).toContain(`code_challenge=${expectedChallenge}`);

    // 1. Untrusted sender origin is rejected WITHOUT consuming legitimate session
    const badOriginRes = await handleExternalOAuthCallback(
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_1', state },
      { origin: 'https://evil.example.com' },
      { expectedWebAppOrigin: origin, now: 1_001_000 },
    );
    expect(badOriginRes).toEqual({ ok: false, error: 'untrusted_origin' });
    expect(await pendingOAuthStorage.getValue()).not.toBeNull();

    // 2. Valid callback exchanges PKCE code_verifier & stores token
    let capturedBody: Record<string, unknown> | null = null;
    const mockFetch = vi.fn(async (_url: RequestInfo | URL, init?: RequestInit) => {
      capturedBody = JSON.parse(String(init?.body ?? '{}'));
      return new Response(
        JSON.stringify({
          access_token: 'rp_ext_live_secret_token',
          token_type: 'Bearer',
          scopes: ['import:write', 'highlights:read', 'highlights:write'],
          token_info: {
            id: 'tok-1',
            browser: 'chrome',
            label: 'ReaderPod Chromium',
            scopes: ['import:write', 'highlights:read', 'highlights:write'],
            created_at: '2026-12-22T12:00:00Z',
          },
          user: { email: 'reader@example.com' },
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      );
    }) as unknown as typeof fetch;

    const okRes = await handleExternalOAuthCallback(
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_valid', state },
      { origin },
      {
        expectedWebAppOrigin: origin,
        now: 1_005_000,
        apiDeps: { fetchImpl: mockFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
      },
    );

    expect(okRes).toEqual({ ok: true, user_email: 'reader@example.com' });
    expect(capturedBody).toMatchObject({
      grant_type: 'authorization_code',
      client_id: 'readerpod-chromium',
      code: 'rp_code_valid',
      code_verifier: pending!.code_verifier,
      redirect_uri: 'https://app.getreaderpod.app/oauth/callback',
    });

    const stored = await authSessionStorage.getValue();
    expect(stored?.access_token).toBe('rp_ext_live_secret_token');
    expect(stored?.user_email).toBe('reader@example.com');

    // 3. Single-use enforcement: replay immediately fails
    const replayRes = await handleExternalOAuthCallback(
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_valid', state },
      { origin },
      { expectedWebAppOrigin: origin, now: 1_006_000 },
    );
    expect(replayRes).toEqual({ ok: false, error: 'missing_oauth_session' });

    // 4. Expired session (>10 min TTL) fails closed
    const expiredReq = await createOAuthAuthorizationRequest('ext-id-123', {
      webAppOrigin: origin,
      now: 2_000_000,
    });
    const expiredRes = await handleExternalOAuthCallback(
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_old', state: expiredReq.state },
      { origin },
      { expectedWebAppOrigin: origin, now: 2_000_000 + 11 * 60_000 },
    );
    expect(expiredRes).toEqual({ ok: false, error: 'oauth_session_expired' });

    // 5. State mismatch fails closed and deletes session
    const mismatchReq = await createOAuthAuthorizationRequest('ext-id-123', {
      webAppOrigin: origin,
      now: 3_000_000,
    });
    const mismatchRes = await handleExternalOAuthCallback(
      { type: 'READERPOD_OAUTH_CALLBACK', code: 'rp_code_x', state: 'wrong_state_value' },
      { origin },
      { expectedWebAppOrigin: origin, now: 3_001_000 },
    );
    expect(mismatchRes).toEqual({ ok: false, error: 'state_mismatch' });
    expect(mismatchReq.state).not.toBe('wrong_state_value');
    expect(await pendingOAuthStorage.getValue()).toBeNull();
  });

  it('retries queued offline imports with stable Idempotency-Key and immediately wipes token + queue on 401', async () => {
    await authSessionStorage.setValue({
      access_token: 'rp_ext_valid',
      scopes: ['import:write', 'highlights:read', 'highlights:write'],
      token_info: null,
      user_email: 'reader@example.com',
      connected_at: Date.now(),
    });

    await enqueueRetryItem(
      {
        kind: 'import',
        body: {
          url: 'https://example.com/offline-essay',
          capture_mode: 'url_only',
          page_title: 'Offline Essay',
        },
      },
      'ext_stable_key_001',
    );

    const seenKeys: string[] = [];
    let callCount = 0;

    // First flush gets 503 -> item stays queued with incremented attempts
    const transientFetch = vi.fn(async (_url: RequestInfo | URL, init?: RequestInit) => {
      callCount += 1;
      const headers = (init?.headers ?? {}) as Record<string, string>;
      seenKeys.push(headers['Idempotency-Key'] ?? '');
      if (callCount === 1) {
        return new Response(JSON.stringify({ error_code: 'unavailable' }), { status: 503 });
      }
      return new Response(
        JSON.stringify({
          library_item_id: 'item-1',
          article_id: 'art-1',
          import_status: 'ready',
          visibility_zone: 'public',
        }),
        { status: 201 },
      );
    }) as unknown as typeof fetch;

    const firstFlush = await flushRetryQueue({
      force: true,
      apiDeps: { fetchImpl: transientFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
    });
    expect(firstFlush).toEqual({
      processed: 1,
      succeeded: 0,
      remaining: 1,
      authExpired: false,
    });

    // Second flush succeeds with IDENTICAL Idempotency-Key
    const secondFlush = await flushRetryQueue({
      force: true,
      apiDeps: { fetchImpl: transientFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
    });
    expect(secondFlush).toEqual({
      processed: 1,
      succeeded: 1,
      remaining: 0,
      authExpired: false,
    });
    expect(seenKeys).toEqual(['ext_stable_key_001', 'ext_stable_key_001']);

    // Now test 401 sign-out wipe!
    await enqueueRetryItem(
      {
        kind: 'import',
        body: {
          url: 'https://example.com/revoked-essay',
          capture_mode: 'url_only',
        },
      },
      'ext_revoked_key_002',
    );

    const onInvalidated = vi.fn();
    const unauthorizedFetch = vi.fn(
      async () => new Response(JSON.stringify({ error_code: 'unauthorized' }), { status: 401 }),
    ) as unknown as typeof fetch;

    const authFlush = await flushRetryQueue({
      force: true,
      apiDeps: { fetchImpl: unauthorizedFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
      onAuthInvalidated: onInvalidated,
    });

    expect(authFlush.authExpired).toBe(true);
    expect(authFlush.remaining).toBe(0);
    expect(await authSessionStorage.getValue()).toBeNull();
    expect(await retryQueueStorage.getValue()).toEqual([]);
    expect(onInvalidated).toHaveBeenCalledTimes(1);
  });

  it('sends explicit empty tags [] and note "" via PATCH /extended/extensions/items/{id} and retries item_update via PATCH', async () => {
    await authSessionStorage.setValue({
      access_token: 'rp_ext_valid',
      scopes: ['import:write', 'highlights:read', 'highlights:write'],
      token_info: null,
      user_email: 'reader@example.com',
      connected_at: Date.now(),
    });

    const requests: Array<{ url: string; method: string; body: Record<string, unknown> }> = [];
    const mockFetch = vi.fn(async (url: RequestInfo | URL, init?: RequestInit) => {
      const parsedBody = JSON.parse(String(init?.body ?? '{}'));
      requests.push({
        url: String(url),
        method: String(init?.method ?? 'GET'),
        body: parsedBody,
      });
      return new Response(
        JSON.stringify({
          library_item_id: 'item-zone-c',
          article_id: 'art-zone-c',
          state: 'queue',
          tags: parsedBody.tags ?? [],
          note: parsedBody.note ?? '',
          updated_at: '2026-12-22T12:35:00Z',
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      );
    }) as unknown as typeof fetch;

    const updated = await updateExtensionLibraryItem(
      'rp_ext_valid',
      'item-zone-c',
      { tags: [], note: '' },
      { fetchImpl: mockFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
    );

    expect(updated.tags).toEqual([]);
    expect(updated.note).toBe('');
    expect(requests[0]).toEqual({
      url: 'https://getreaderpod.app/v1/extended/extensions/items/item-zone-c',
      method: 'PATCH',
      body: { tags: [], note: '' },
    });

    await enqueueRetryItem(
      {
        kind: 'item_update',
        libraryItemId: 'item-zone-c',
        body: { tags: [], note: '', state: 'archive' },
      },
      'ext_item_upd_001',
    );

    const flush = await flushRetryQueue({
      force: true,
      apiDeps: { fetchImpl: mockFetch, apiBaseUrl: 'https://getreaderpod.app/v1' },
    });
    expect(flush).toEqual({
      processed: 1,
      succeeded: 1,
      remaining: 0,
      authExpired: false,
    });
    expect(requests[1]).toEqual({
      url: 'https://getreaderpod.app/v1/extended/extensions/items/item-zone-c',
      method: 'PATCH',
      body: { tags: [], note: '', state: 'archive' },
    });
  });
});
