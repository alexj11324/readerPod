import { describe, expect, it, vi } from 'vitest';
import { initializeProductAccount, productAccountReady } from '../lib/productAccount';

const signal = () => new AbortController().signal;
const token = async () => 'synthetic-clerk-session';
const varyHeaders = { 'Cache-Control': 'private, no-store', Vary: 'Authorization' };
const json = (body: Record<string, unknown>, init?: ResponseInit) =>
  new Response(JSON.stringify(body), init);

describe('ReaderPod product account setup', () => {
  it('only reads account state for returning users', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ required: false }));
    expect(await productAccountReady(token, signal(), fetcher)).toBe(true);
    expect(fetcher).toHaveBeenCalledExactlyOnceWith(
      '/v1/users/me/onboarding',
      expect.objectContaining({
        headers: { Authorization: 'Bearer synthetic-clerk-session', Accept: 'application/json' },
        credentials: 'omit',
        redirect: 'error',
      }),
    );
  });

  it('tells a signed-in user when ReaderPod setup is needed', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({}, { status: 401 }));
    expect(await productAccountReady(token, signal(), fetcher)).toBe(false);
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it('uses the shared explicit setup contract without sending an account id', async () => {
    const fetcher = vi
      .fn<typeof fetch>()
      .mockResolvedValue(json({ policy: 'readerpod-account-v1', ready: true }, { headers: varyHeaders }));
    await expect(initializeProductAccount(token, signal(), fetcher)).resolves.toBe(false);
    expect(fetcher).toHaveBeenCalledExactlyOnceWith(
      '/v1/users/session/initialize',
      expect.objectContaining({
        method: 'POST',
        body: '{}',
        cache: 'no-store',
        credentials: 'omit',
        redirect: 'error',
      }),
    );
  });

  it('accepts new account creation only from the trusted no-store response header', async () => {
    const receipt = { policy: 'readerpod-account-v1', ready: true };
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json(receipt, {
      headers: { ...varyHeaders, 'X-ReaderPod-Account-Created': 'true' },
    }));
    await expect(initializeProductAccount(token, signal(), fetcher)).resolves.toBe(true);
  });

  it('rejects an unauthorized, invalid, or publicly cached receipt', async () => {
    for (const r of [
      json({}, { status: 401 }),
      json({ policy: 'readerpod-account-v1', ready: false }, { headers: varyHeaders }),
      json(
        { policy: 'readerpod-account-v1', ready: true },
        { headers: { ...varyHeaders, 'Cache-Control': 'public, no-store' } },
      ),
    ]) {
      const fetcher = vi.fn<typeof fetch>().mockResolvedValue(r);
      await expect(initializeProductAccount(token, signal(), fetcher)).rejects.toThrow();
      expect(fetcher).toHaveBeenCalledTimes(1);
    }
  });

  it('does not send on session loss or cancellation', async () => {
    const controller = new AbortController();
    controller.abort();
    const fetcher = vi.fn<typeof fetch>();
    await expect(initializeProductAccount(async () => null, signal(), fetcher)).rejects.toThrow();
    await expect(productAccountReady(token, controller.signal, fetcher)).rejects.toThrow();
    expect(fetcher).not.toHaveBeenCalled();
  });
});
