export type SessionToken = () => Promise<string | null>;

const SETUP = '/v1/users/session/initialize';

export async function productAccountReady(
  getToken: SessionToken,
  signal: AbortSignal,
  fetcher: typeof fetch = fetch,
): Promise<boolean> {
  const token = await getToken();
  if (!token || signal.aborted) throw new Error('Sign in again to check your ReaderPod account.');
  const response = await fetcher('/v1/users/me/onboarding', {
    headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
    signal,
    cache: 'no-store',
    credentials: 'omit',
    redirect: 'error',
  });
  if (response.status === 401) return false;
  if (!response.ok) throw new Error('ReaderPod could not check your account. Try again.');
  const body: unknown = await response.json();
  if (
    typeof body !== 'object' ||
    body === null ||
    typeof (body as { required?: unknown }).required !== 'boolean'
  ) {
    throw new Error('ReaderPod received an unexpected account response.');
  }
  return true;
}

export async function initializeProductAccount(
  getToken: SessionToken,
  signal: AbortSignal,
  fetcher: typeof fetch = fetch,
): Promise<boolean> {
  const token = await getToken();
  if (!token || signal.aborted) throw new Error('Sign in again to finish setup.');
  const response = await fetcher(SETUP, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/json',
      'Content-Type': 'application/json',
    },
    body: '{}',
    signal,
    cache: 'no-store',
    credentials: 'omit',
    redirect: 'error',
  });
  if (response.status === 401) {
    throw new Error('ReaderPod could not authorize setup for this account. Try signing in again.');
  }
  if (!response.ok) {
    throw new Error('ReaderPod account setup is temporarily unavailable. Try again.');
  }
  const cache = new Set(
    response.headers
      .get('cache-control')
      ?.toLowerCase()
      .split(',')
      .map((s) => s.trim()),
  );
  const vary = new Set(
    response.headers
      .get('vary')
      ?.toLowerCase()
      .split(',')
      .map((s) => s.trim()),
  );
  const raw = await response.text();
  if (
    cache.has('public') ||
    !cache.has('private') ||
    !cache.has('no-store') ||
    !vary.has('authorization') ||
    raw.length > 1024
  ) {
    throw new Error('ReaderPod received an unexpected setup response.');
  }
  const body: unknown = JSON.parse(raw);
  if (
    typeof body !== 'object' ||
    body === null ||
    Object.keys(body).length !== 2 ||
    (body as { policy?: unknown }).policy !== 'readerpod-account-v1' ||
    (body as { ready?: unknown }).ready !== true
  ) {
    throw new Error('ReaderPod received an unexpected setup response.');
  }
  return response.headers.get('X-ReaderPod-Account-Created') === 'true';
}
