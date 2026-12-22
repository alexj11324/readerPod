import { storage } from '@wxt-dev/storage';
import type {
  CachedLookup,
  PendingOAuthState,
  RetryQueueItem,
  StoredAuthSession,
} from './types';

export const MAX_LOOKUP_CACHE_ENTRIES = 50;

/**
 * Lock chrome.storage.local to TRUSTED_CONTEXTS only so untrusted content
 * scripts can NEVER read OAuth bearer tokens or private cached metadata.
 */
export async function hardenLocalStorageAccess(): Promise<void> {
  try {
    const localArea = (
      globalThis as unknown as {
        chrome?: {
          storage?: {
            local?: {
              setAccessLevel?: (opts: {
                accessLevel: 'TRUSTED_CONTEXTS' | 'TRUSTED_AND_UNTRUSTED_CONTEXTS';
              }) => Promise<void> | void;
            };
          };
        };
      }
    ).chrome?.storage?.local;

    if (typeof localArea?.setAccessLevel === 'function') {
      await localArea.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' });
    }
  } catch {
    // Non-fatal in test environments without setAccessLevel
  }
}

export const authSessionStorage = storage.defineItem<StoredAuthSession | null>(
  'local:readerpod_auth_session',
  { fallback: null },
);

export const pendingOAuthStorage = storage.defineItem<PendingOAuthState | null>(
  'session:readerpod_pending_oauth',
  { fallback: null },
);

export const retryQueueStorage = storage.defineItem<RetryQueueItem[]>(
  'local:readerpod_retry_queue',
  { fallback: [] },
);

export const lookupCacheStorage = storage.defineItem<Record<string, CachedLookup>>(
  'local:readerpod_lookup_cache',
  { fallback: {} },
);

export const autoRestorePrefStorage = storage.defineItem<boolean>(
  'local:readerpod_auto_restore',
  { fallback: false },
);

export const tabHighlighterModeStorage = storage.defineItem<Record<string, boolean>>(
  'session:readerpod_highlighter_tabs',
  { fallback: {} },
);

export async function putCachedLookup(entry: CachedLookup): Promise<void> {
  const current = await lookupCacheStorage.getValue();
  const next: Record<string, CachedLookup> = {
    ...current,
    [entry.normalized_url]: entry,
  };

  const keys = Object.keys(next);
  if (keys.length > MAX_LOOKUP_CACHE_ENTRIES) {
    const sorted = keys.sort(
      (a, b) => (next[a]?.updated_at ?? 0) - (next[b]?.updated_at ?? 0),
    );
    const excess = keys.length - MAX_LOOKUP_CACHE_ENTRIES;
    for (let i = 0; i < excess; i += 1) {
      const k = sorted[i];
      if (k !== undefined) delete next[k];
    }
  }

  await lookupCacheStorage.setValue(next);
}

export async function getCachedLookup(normalizedUrl: string): Promise<CachedLookup | null> {
  const current = await lookupCacheStorage.getValue();
  return current[normalizedUrl] ?? null;
}

export async function clearAllUserData(): Promise<void> {
  await Promise.all([
    authSessionStorage.setValue(null),
    pendingOAuthStorage.setValue(null),
    retryQueueStorage.setValue([]),
    lookupCacheStorage.setValue({}),
    tabHighlighterModeStorage.setValue({}),
  ]);
}
