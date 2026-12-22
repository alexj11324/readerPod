import { getApiBaseUrl, OAUTH_CLIENT_ID } from './config';
import type {
  CreateHighlightRequest,
  CreateHighlightResponse,
  ExtensionHighlight,
  ExtensionImportRequest,
  ExtensionImportResponse,
  ExtensionItemUpdateRequest,
  ExtensionItemUpdateResponse,
  ExtensionLookupResponse,
  ExtensionMeResponse,
  OAuthTokenResponse,
  UpdateHighlightRequest,
} from './types';

export class ApiError extends Error {
  readonly status: number;
  readonly errorCode: string;
  readonly retryAfterMs: number | null;
  readonly isNetworkError: boolean;
  readonly isAuthError: boolean;
  readonly isRetryable: boolean;

  constructor(options: {
    message: string;
    status: number;
    errorCode?: string;
    retryAfterMs?: number | null;
    isNetworkError?: boolean;
  }) {
    super(options.message);
    this.name = 'ApiError';
    this.status = options.status;
    this.errorCode = options.errorCode ?? 'api_error';
    this.retryAfterMs = options.retryAfterMs ?? null;
    this.isNetworkError = Boolean(options.isNetworkError);
    this.isAuthError = options.status === 401;
    this.isRetryable =
      Boolean(options.isNetworkError) || options.status === 429 || options.status >= 500;
  }
}

export function parseRetryAfterMs(headerVal: string | null): number | null {
  if (!headerVal) return null;
  const trimmed = headerVal.trim();
  if (/^\d+$/.test(trimmed)) {
    return Math.max(0, Number.parseInt(trimmed, 10) * 1000);
  }
  const dateMs = Date.parse(trimmed);
  if (!Number.isNaN(dateMs)) {
    return Math.max(0, dateMs - Date.now());
  }
  return null;
}

export function createIdempotencyKey(prefix = 'ext'): string {
  const rand =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID().replace(/-/g, '')
      : `${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 14)}`;
  return `${prefix}_${rand}`.slice(0, 128);
}

interface RequestOptions {
  method: 'GET' | 'POST' | 'PATCH' | 'DELETE';
  path: string;
  token?: string;
  body?: unknown;
  idempotencyKey?: string;
  fetchImpl?: typeof fetch;
  apiBaseUrl?: string;
}

async function requestJson<T>(
  opts: RequestOptions,
): Promise<{ status: number; data: T }> {
  const fetchFn = opts.fetchImpl ?? fetch;
  const baseUrl = (opts.apiBaseUrl ?? getApiBaseUrl()).replace(/\/+$/, '');
  const url = `${baseUrl}${opts.path.startsWith('/') ? opts.path : `/${opts.path}`}`;

  const headers: Record<string, string> = {
    Accept: 'application/json',
  };

  if (opts.token) {
    headers.Authorization = `Bearer ${opts.token}`;
  }
  if (opts.idempotencyKey) {
    headers['Idempotency-Key'] = opts.idempotencyKey;
  }
  if (opts.body !== undefined) {
    headers['Content-Type'] = 'application/json';
  }

  let response: Response;
  try {
    response = await fetchFn(url, {
      method: opts.method,
      headers,
      body: opts.body !== undefined ? JSON.stringify(opts.body) : undefined,
      credentials: 'omit',
      cache: 'no-store',
    });
  } catch (err) {
    throw new ApiError({
      message: err instanceof Error ? err.message : 'Network request failed',
      status: 0,
      errorCode: 'network_error',
      isNetworkError: true,
    });
  }

  if (response.status === 204) {
    return { status: 204, data: undefined as unknown as T };
  }

  let parsedBody: unknown = null;
  const text = await response.text();
  if (text.length > 0) {
    try {
      parsedBody = JSON.parse(text);
    } catch {
      parsedBody = { message: text };
    }
  }

  if (!response.ok) {
    const errObj =
      parsedBody && typeof parsedBody === 'object'
        ? (parsedBody as Record<string, unknown>)
        : {};
    const errorCode =
      typeof errObj.error_code === 'string'
        ? errObj.error_code
        : typeof errObj.error === 'string'
          ? errObj.error
          : typeof errObj.code === 'string'
            ? errObj.code
            : `http_${response.status}`;
    const message =
      typeof errObj.message === 'string'
        ? errObj.message
        : typeof errObj.detail === 'string'
          ? errObj.detail
          : `Request failed with status ${response.status}`;

    throw new ApiError({
      message,
      status: response.status,
      errorCode,
      retryAfterMs: parseRetryAfterMs(response.headers.get('Retry-After')),
    });
  }

  return { status: response.status, data: parsedBody as T };
}

export interface ApiClientDeps {
  fetchImpl?: typeof fetch;
  apiBaseUrl?: string;
}

export async function exchangeOAuthCode(
  params: {
    code: string;
    codeVerifier: string;
    redirectUri: string;
  },
  deps?: ApiClientDeps,
): Promise<OAuthTokenResponse> {
  const { data } = await requestJson<OAuthTokenResponse>({
    method: 'POST',
    path: '/extended/extensions/oauth/token',
    body: {
      grant_type: 'authorization_code',
      client_id: OAUTH_CLIENT_ID,
      code: params.code,
      code_verifier: params.codeVerifier,
      redirect_uri: params.redirectUri,
    },
    ...deps,
  });
  return data;
}

export async function revokeOAuthToken(
  token: string,
  deps?: ApiClientDeps,
): Promise<void> {
  await requestJson<void>({
    method: 'POST',
    path: '/extended/extensions/oauth/revoke',
    token,
    ...deps,
  });
}

export async function fetchExtensionMe(
  token: string,
  deps?: ApiClientDeps,
): Promise<ExtensionMeResponse> {
  const { data } = await requestJson<ExtensionMeResponse>({
    method: 'GET',
    path: '/extended/extensions/me',
    token,
    ...deps,
  });
  return data;
}

export async function submitExtensionImport(
  token: string,
  payload: ExtensionImportRequest,
  idempotencyKey: string,
  deps?: ApiClientDeps,
): Promise<{ status: number; data: ExtensionImportResponse }> {
  return requestJson<ExtensionImportResponse>({
    method: 'POST',
    path: '/extended/extensions/imports',
    token,
    idempotencyKey,
    body: payload,
    ...deps,
  });
}

export async function updateExtensionLibraryItem(
  token: string,
  itemId: string,
  payload: ExtensionItemUpdateRequest,
  deps?: ApiClientDeps,
): Promise<ExtensionItemUpdateResponse> {
  const { data } = await requestJson<ExtensionItemUpdateResponse>({
    method: 'PATCH',
    path: `/extended/extensions/items/${encodeURIComponent(itemId)}`,
    token,
    body: payload,
    ...deps,
  });
  return data;
}

export async function lookupExtensionUrl(
  token: string,
  normalizedUrl: string,
  deps?: ApiClientDeps,
): Promise<ExtensionLookupResponse> {
  const query = new URLSearchParams({ url: normalizedUrl }).toString();
  const { data } = await requestJson<ExtensionLookupResponse>({
    method: 'GET',
    path: `/extended/extensions/lookup?${query}`,
    token,
    ...deps,
  });
  return data;
}

export async function listExtensionHighlights(
  token: string,
  params: { url?: string; libraryItemId?: string },
  deps?: ApiClientDeps,
): Promise<{ highlights: ExtensionHighlight[] }> {
  const qs = new URLSearchParams();
  if (params.url) qs.set('url', params.url);
  if (params.libraryItemId) qs.set('library_item_id', params.libraryItemId);
  const { data } = await requestJson<{ highlights: ExtensionHighlight[] }>({
    method: 'GET',
    path: `/extended/extensions/highlights?${qs.toString()}`,
    token,
    ...deps,
  });
  return data;
}

export async function createExtensionHighlight(
  token: string,
  payload: CreateHighlightRequest,
  idempotencyKey: string,
  deps?: ApiClientDeps,
): Promise<{ status: number; data: CreateHighlightResponse }> {
  return requestJson<CreateHighlightResponse>({
    method: 'POST',
    path: '/extended/extensions/highlights',
    token,
    idempotencyKey,
    body: payload,
    ...deps,
  });
}

export async function updateExtensionHighlight(
  token: string,
  highlightId: string,
  payload: UpdateHighlightRequest,
  deps?: ApiClientDeps,
): Promise<ExtensionHighlight> {
  const { data } = await requestJson<ExtensionHighlight | { highlight: ExtensionHighlight }>({
    method: 'PATCH',
    path: `/extended/extensions/highlights/${encodeURIComponent(highlightId)}`,
    token,
    body: payload,
    ...deps,
  });
  if (data && typeof data === 'object' && 'highlight' in data && data.highlight) {
    return data.highlight;
  }
  return data as ExtensionHighlight;
}

export async function deleteExtensionHighlight(
  token: string,
  highlightId: string,
  deps?: ApiClientDeps,
): Promise<void> {
  await requestJson<void>({
    method: 'DELETE',
    path: `/extended/extensions/highlights/${encodeURIComponent(highlightId)}`,
    token,
    ...deps,
  });
}
