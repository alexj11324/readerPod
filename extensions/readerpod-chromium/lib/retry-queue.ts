import { browser } from '@wxt-dev/browser';
import {
  ApiError,
  type ApiClientDeps,
  createExtensionHighlight,
  deleteExtensionHighlight,
  submitExtensionImport,
  updateExtensionHighlight,
  updateExtensionLibraryItem,
} from './api';
import { RETRY_ALARM_NAME } from './config';
import { authSessionStorage, clearAllUserData, retryQueueStorage } from './storage';
import type { RetryQueueItem, RetryQueuePayload } from './types';

export const MAX_RETRY_ATTEMPTS = 6;
export const MAX_QUEUE_LENGTH = 50;
const BASE_BACKOFF_MS = 30_000; // 30s (MV3 alarms minimum practical delay)
const MAX_BACKOFF_MS = 15 * 60_000; // 15m

export function computeNextBackoffMs(attempts: number, retryAfterMs: number | null): number {
  const exp = Math.min(MAX_BACKOFF_MS, BASE_BACKOFF_MS * Math.pow(2, Math.max(0, attempts - 1)));
  return Math.max(exp, retryAfterMs ?? 0);
}

export async function scheduleRetryAlarm(delayMs: number): Promise<void> {
  try {
    const delayInMinutes = Math.max(0.5, delayMs / 60_000);
    await browser.alarms.create(RETRY_ALARM_NAME, { delayInMinutes });
  } catch {
    // Non-fatal in minimal test environments
  }
}

export async function clearRetryAlarm(): Promise<void> {
  try {
    await browser.alarms.clear(RETRY_ALARM_NAME);
  } catch {
    // Non-fatal
  }
}

export async function enqueueRetryItem(
  payload: RetryQueuePayload,
  idempotencyKey: string,
  retryAfterMs: number | null = null,
): Promise<RetryQueueItem> {
  const queue = await retryQueueStorage.getValue();
  const existing = queue.find((item) => item.idempotencyKey === idempotencyKey);
  if (existing) {
    return existing;
  }

  const now = Date.now();
  const delayMs = computeNextBackoffMs(1, retryAfterMs);
  const newItem: RetryQueueItem = {
    id: `rq_${now.toString(36)}_${Math.random().toString(36).slice(2, 8)}`,
    idempotencyKey,
    payload,
    attempts: 1,
    nextAttemptAt: now + delayMs,
    createdAt: now,
  };

  const nextQueue = [...queue, newItem].slice(-MAX_QUEUE_LENGTH);
  await retryQueueStorage.setValue(nextQueue);
  await scheduleRetryAlarm(delayMs);
  return newItem;
}

export interface FlushQueueResult {
  processed: number;
  succeeded: number;
  remaining: number;
  authExpired: boolean;
}

export async function handleAuthInvalidation(onAuthInvalidated?: () => Promise<void> | void): Promise<void> {
  await clearAllUserData();
  await clearRetryAlarm();
  if (onAuthInvalidated) {
    await onAuthInvalidated();
  }
}

/**
 * Flush due items in the persistent chrome.storage.local retry queue.
 * - Immediately wipes auth + clears queue on any 401 response.
 * - Drops permanent 4xx errors (except 429) without infinite looping.
 * - Re-schedules alarm for remaining items.
 */
export async function flushRetryQueue(options?: {
  now?: number;
  force?: boolean;
  apiDeps?: ApiClientDeps;
  onAuthInvalidated?: () => Promise<void> | void;
}): Promise<FlushQueueResult> {
  const session = await authSessionStorage.getValue();
  const queue = await retryQueueStorage.getValue();

  if (!session?.access_token) {
    if (queue.length > 0) {
      await retryQueueStorage.setValue([]);
    }
    await clearRetryAlarm();
    return { processed: 0, succeeded: 0, remaining: 0, authExpired: false };
  }

  if (queue.length === 0) {
    await clearRetryAlarm();
    return { processed: 0, succeeded: 0, remaining: 0, authExpired: false };
  }

  const now = options?.now ?? Date.now();
  const remaining: RetryQueueItem[] = [];
  let processed = 0;
  let succeeded = 0;

  for (const item of queue) {
    if (!options?.force && item.nextAttemptAt > now) {
      remaining.push(item);
      continue;
    }

    processed += 1;
    try {
      await executeQueuePayload(session.access_token, item, options?.apiDeps);
      succeeded += 1;
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        // 401: Immediately wipe stored token, stop all retries, prompt OAuth Sign In
        await handleAuthInvalidation(options?.onAuthInvalidated);
        return {
          processed,
          succeeded,
          remaining: 0,
          authExpired: true,
        };
      }

      const retryable = err instanceof ApiError ? err.isRetryable : true;
      const retryAfterMs = err instanceof ApiError ? err.retryAfterMs : null;

      if (retryable && item.attempts < MAX_RETRY_ATTEMPTS) {
        const nextAttempts = item.attempts + 1;
        const backoffMs = computeNextBackoffMs(nextAttempts, retryAfterMs);
        remaining.push({
          ...item,
          attempts: nextAttempts,
          nextAttemptAt: now + backoffMs,
        });
      }
      // Non-retryable 4xx or max attempts exceeded -> drop cleanly
    }
  }

  await retryQueueStorage.setValue(remaining);
  if (remaining.length > 0) {
    const earliest = Math.min(...remaining.map((r) => r.nextAttemptAt));
    await scheduleRetryAlarm(Math.max(BASE_BACKOFF_MS, earliest - now));
  } else {
    await clearRetryAlarm();
  }

  return {
    processed,
    succeeded,
    remaining: remaining.length,
    authExpired: false,
  };
}

async function executeQueuePayload(
  token: string,
  item: RetryQueueItem,
  apiDeps?: ApiClientDeps,
): Promise<void> {
  const { payload, idempotencyKey } = item;
  switch (payload.kind) {
    case 'import':
      await submitExtensionImport(token, payload.body, idempotencyKey, apiDeps);
      return;
    case 'item_update':
      await updateExtensionLibraryItem(token, payload.libraryItemId, payload.body, apiDeps);
      return;
    case 'highlight_create':
      await createExtensionHighlight(token, payload.body, idempotencyKey, apiDeps);
      return;
    case 'highlight_update':
      await updateExtensionHighlight(token, payload.highlightId, payload.body, apiDeps);
      return;
    case 'highlight_delete':
      await deleteExtensionHighlight(token, payload.highlightId, apiDeps);
      return;
  }
}
