declare const __READERPOD_TEST_MODE__: boolean | undefined;
declare const __READERPOD_ENV__: 'production' | 'staging' | 'test' | undefined;
declare const __READERPOD_DEFAULT_API_BASE_URL__: string | undefined;
declare const __READERPOD_DEFAULT_WEB_APP_ORIGIN__: string | undefined;

export const OAUTH_CLIENT_ID = 'readerpod-chromium';
export const OAUTH_SCOPES = [
  'import:write',
  'highlights:read',
  'highlights:write',
] as const;

export const OAUTH_SESSION_TTL_MS = 10 * 60 * 1000; // 10 minutes
export const DOM_MAX_UTF8_BYTES = 2 * 1024 * 1024; // 2,097,152 bytes (2 MB)
export const MAX_INLINE_SVG_BYTES = 8 * 1024; // 8 KB
export const MAX_DATA_URI_BYTES = 16 * 1024; // 16 KB
export const RETRY_ALARM_NAME = 'readerpod-retry-queue';
export const AUTO_RESTORE_SCRIPT_ID = 'readerpod-auto-restore';

function readEnv(key: 'VITE_API_BASE_URL' | 'VITE_WEB_APP_ORIGIN'): string | undefined {
  try {
    const env = (import.meta as unknown as { env?: Record<string, string | undefined> }).env;
    const val = env?.[key];
    return typeof val === 'string' && val.trim().length > 0 ? val.trim() : undefined;
  } catch {
    return undefined;
  }
}

export function getBuildEnvironment(): 'production' | 'staging' | 'test' {
  if (typeof __READERPOD_ENV__ !== 'undefined') {
    return __READERPOD_ENV__;
  }
  return 'production';
}

export function isStagingMode(): boolean {
  return getBuildEnvironment() === 'staging';
}

export function isTestMode(): boolean {
  return typeof __READERPOD_TEST_MODE__ !== 'undefined' && Boolean(__READERPOD_TEST_MODE__);
}

export function getApiBaseUrl(): string {
  const compileDefault =
    typeof __READERPOD_DEFAULT_API_BASE_URL__ !== 'undefined'
      ? __READERPOD_DEFAULT_API_BASE_URL__
      : 'https://getreaderpod.app/v1';
  const raw = readEnv('VITE_API_BASE_URL') ?? compileDefault;
  return raw.replace(/\/+$/, '');
}

export function getWebAppOrigin(): string {
  const compileDefault =
    typeof __READERPOD_DEFAULT_WEB_APP_ORIGIN__ !== 'undefined'
      ? __READERPOD_DEFAULT_WEB_APP_ORIGIN__
      : 'https://app.getreaderpod.app';
  const raw = readEnv('VITE_WEB_APP_ORIGIN') ?? compileDefault;
  return new URL(raw).origin;
}

export function getOAuthRedirectUri(): string {
  return `${getWebAppOrigin()}/oauth/callback`;
}

export function buildItemReaderUrl(libraryItemId: string): string {
  return `${getWebAppOrigin()}/item/${encodeURIComponent(libraryItemId)}`;
}
