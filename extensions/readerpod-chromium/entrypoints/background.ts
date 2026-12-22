import { defineBackground } from 'wxt/utils/define-background';
import { browser } from '@wxt-dev/browser';
import {
  ApiError,
  createExtensionHighlight,
  createIdempotencyKey,
  deleteExtensionHighlight,
  lookupExtensionUrl,
  revokeOAuthToken,
  submitExtensionImport,
  updateExtensionHighlight,
  updateExtensionLibraryItem,
} from '../lib/api';
import {
  AUTO_RESTORE_SCRIPT_ID,
  buildItemReaderUrl,
  RETRY_ALARM_NAME,
} from '../lib/config';

declare const __READERPOD_TEST_MODE__: boolean | undefined;
import { onMessage } from '../lib/messaging';
import {
  createOAuthAuthorizationRequest,
  handleExternalOAuthCallback,
} from '../lib/oauth';
import {
  enqueueRetryItem,
  flushRetryQueue,
  handleAuthInvalidation,
} from '../lib/retry-queue';
import {
  authSessionStorage,
  autoRestorePrefStorage,
  getCachedLookup,
  hardenLocalStorageAccess,
  putCachedLookup,
  retryQueueStorage,
  tabHighlighterModeStorage,
} from '../lib/storage';
import type { DomCaptureResult, ExtensionHighlight } from '../lib/types';
import { checkUrlRestrictions, normalizeUrl } from '../lib/url';

const MENU_SAVE_PAGE = 'readerpod-save-page';
const MENU_SAVE_LINK = 'readerpod-save-link';
const MENU_HIGHLIGHT = 'readerpod-highlight-selection';
const MENU_HIGHLIGHT_NOTE = 'readerpod-highlight-with-note';

const OPTIONAL_HOST_ORIGINS = ['https://*/*', 'http://*/*'];

function registerContextMenus(): void {
  try {
    chrome.contextMenus.removeAll(() => {
      // Ignore lastError during re-registration
      void chrome.runtime.lastError;
      chrome.contextMenus.create({
        id: MENU_SAVE_PAGE,
        title: 'Save page to ReaderPod',
        contexts: ['page'],
      });
      chrome.contextMenus.create({
        id: MENU_SAVE_LINK,
        title: 'Save link to ReaderPod',
        contexts: ['link'],
      });
      chrome.contextMenus.create({
        id: MENU_HIGHLIGHT,
        title: 'Highlight to ReaderPod',
        contexts: ['selection'],
      });
      chrome.contextMenus.create({
        id: MENU_HIGHLIGHT_NOTE,
        title: 'Highlight with note',
        contexts: ['selection'],
      });
    });
  } catch {
    // Context menus may be absent in minimal test harnesses
  }
}

async function hasHostPermissions(origins: string[]): Promise<boolean> {
  try {
    return await browser.permissions.contains({ origins });
  } catch {
    return false;
  }
}

async function resolveAutoRestoreMatches(): Promise<string[] | null> {
  if (await hasHostPermissions(OPTIONAL_HOST_ORIGINS)) {
    return OPTIONAL_HOST_ORIGINS;
  }
  if (typeof __READERPOD_TEST_MODE__ !== 'undefined' && __READERPOD_TEST_MODE__) {
    const testOrigins = ['http://127.0.0.1/*', 'http://localhost/*'];
    if (await hasHostPermissions(testOrigins)) {
      return testOrigins;
    }
  }
  return null;
}

async function unregisterAutoRestoreContentScript(): Promise<void> {
  try {
    const existing = await chrome.scripting.getRegisteredContentScripts({
      ids: [AUTO_RESTORE_SCRIPT_ID],
    });
    if (existing.length > 0) {
      await chrome.scripting.unregisterContentScripts({
        ids: [AUTO_RESTORE_SCRIPT_ID],
      });
    }
  } catch {
    // Non-fatal
  }
}

async function syncAutoRestoreRegistration(): Promise<boolean> {
  const session = await authSessionStorage.getValue();
  const enabled = await autoRestorePrefStorage.getValue();

  if (!session?.access_token || !enabled) {
    await unregisterAutoRestoreContentScript();
    return false;
  }

  const matches = await resolveAutoRestoreMatches();
  if (!matches) {
    await unregisterAutoRestoreContentScript();
    return false;
  }

  try {
    await unregisterAutoRestoreContentScript();
    await chrome.scripting.registerContentScripts([
      {
        id: AUTO_RESTORE_SCRIPT_ID,
        js: ['highlighter.js'],
        matches,
        runAt: 'document_idle',
        persistAcrossSessions: true,
      },
    ]);
    return true;
  } catch {
    return false;
  }
}

async function ensureHighlighterInjected(tabId: number): Promise<boolean> {
  try {
    await chrome.scripting.executeScript({
      target: { tabId },
      files: ['highlighter.js'],
    });
    return true;
  } catch {
    return false;
  }
}

async function sendTabCommand<T = unknown>(
  tabId: number,
  payload: Record<string, unknown>,
): Promise<T | null> {
  const injected = await ensureHighlighterInjected(tabId);
  if (!injected) return null;
  try {
    return (await chrome.tabs.sendMessage(tabId, payload)) as T;
  } catch {
    return null;
  }
}

async function showTabToast(
  tabId: number | undefined,
  message: string,
  variant: 'success' | 'info' | 'error' = 'success',
): Promise<void> {
  if (typeof tabId !== 'number') return;
  await sendTabCommand(tabId, {
    type: 'READERPOD_SHOW_TOAST',
    message,
    variant,
  });
}

async function handleApiFailure(err: unknown): Promise<{ authExpired: boolean; message: string }> {
  if (err instanceof ApiError && err.isAuthError) {
    await handleAuthInvalidation(unregisterAutoRestoreContentScript);
    return {
      authExpired: true,
      message: 'Your ReaderPod session expired. Please sign in again.',
    };
  }
  return {
    authExpired: false,
    message: err instanceof Error ? err.message : 'Request failed.',
  };
}

async function saveUrlQuickAction(
  rawUrl: string | undefined,
  title: string | undefined,
  tabId: number | undefined,
): Promise<void> {
  const session = await authSessionStorage.getValue();
  if (!session?.access_token) {
    await showTabToast(tabId, 'Sign in via the ReaderPod icon first.', 'info');
    return;
  }

  const check = checkUrlRestrictions(rawUrl);
  if (!check.allowed) {
    await showTabToast(tabId, check.message, 'error');
    return;
  }

  const idempotencyKey = createIdempotencyKey('ext');
  const body = {
    url: check.normalizedUrl,
    capture_mode: 'url_only' as const,
    page_title: title ?? null,
  };

  try {
    const res = await submitExtensionImport(session.access_token, body, idempotencyKey);
    const dedup = res.status === 200 || Boolean(res.data.deduplicated);
    await showTabToast(
      tabId,
      dedup ? 'Already in ReaderPod Queue' : 'Saved to ReaderPod Queue',
      'success',
    );
  } catch (err) {
    if (err instanceof ApiError && err.isAuthError) {
      await handleAuthInvalidation(unregisterAutoRestoreContentScript);
      await showTabToast(tabId, 'Session expired. Sign in to ReaderPod again.', 'error');
      return;
    }
    if (err instanceof ApiError && err.isRetryable) {
      await enqueueRetryItem({ kind: 'import', body }, idempotencyKey, err.retryAfterMs);
      await showTabToast(tabId, 'Offline — queued to save automatically', 'info');
      return;
    }
    await showTabToast(
      tabId,
      err instanceof Error ? err.message : 'Could not save page.',
      'error',
    );
  }
}

async function highlightSelectionAction(
  tabId: number | undefined,
  rawUrl: string | undefined,
  openNote: boolean,
): Promise<void> {
  if (typeof tabId !== 'number') return;

  const session = await authSessionStorage.getValue();
  if (!session?.access_token) {
    await showTabToast(tabId, 'Sign in via the ReaderPod icon to highlight.', 'info');
    return;
  }

  const check = checkUrlRestrictions(rawUrl);
  if (!check.allowed) {
    await showTabToast(tabId, check.message, 'error');
    return;
  }

  await sendTabCommand(tabId, {
    type: 'READERPOD_HIGHLIGHT_SELECTION',
    openNote,
  });
}

async function getActiveTab(): Promise<chrome.tabs.Tab | null> {
  try {
    const tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    return tabs[0] ?? null;
  } catch {
    return null;
  }
}

async function updateCachedHighlights(
  normalizedUrl: string,
  updater: (prev: ExtensionHighlight[]) => ExtensionHighlight[],
): Promise<void> {
  const existing = await getCachedLookup(normalizedUrl);
  if (!existing) return;
  await putCachedLookup({
    ...existing,
    highlights: updater(existing.highlights),
    updated_at: Date.now(),
  });
}

export default defineBackground(() => {
  // 1. Harden local storage IMMEDIATELY on SW top-level startup
  void hardenLocalStorageAccess();

  // 2. Register ALL Chrome event listeners synchronously at SW top level
  chrome.runtime.onInstalled.addListener(() => {
    void hardenLocalStorageAccess();
    registerContextMenus();
    void syncAutoRestoreRegistration();
  });

  chrome.runtime.onStartup.addListener(() => {
    void hardenLocalStorageAccess();
    void syncAutoRestoreRegistration();
    void flushRetryQueue({ onAuthInvalidated: unregisterAutoRestoreContentScript });
  });

  chrome.alarms.onAlarm.addListener((alarm) => {
    if (alarm.name === RETRY_ALARM_NAME) {
      void flushRetryQueue({ onAuthInvalidated: unregisterAutoRestoreContentScript });
    }
  });

  chrome.permissions.onRemoved.addListener(() => {
    void (async () => {
      const matches = await resolveAutoRestoreMatches();
      if (!matches) {
        await autoRestorePrefStorage.setValue(false);
        await unregisterAutoRestoreContentScript();
      }
    })();
  });

  chrome.runtime.onMessageExternal.addListener((message, sender, sendResponse) => {
    void handleExternalOAuthCallback(message, sender)
      .then(async (result) => {
        if (result.ok) {
          await syncAutoRestoreRegistration();
        }
        sendResponse(result);
      })
      .catch(() => {
        sendResponse({ ok: false, error: 'unexpected_oauth_error' });
      });
    return true;
  });

  chrome.contextMenus.onClicked.addListener((info, tab) => {
    const tabId = tab?.id;
    switch (info.menuItemId) {
      case MENU_SAVE_PAGE:
        void saveUrlQuickAction(info.pageUrl ?? tab?.url, tab?.title, tabId);
        break;
      case MENU_SAVE_LINK:
        void saveUrlQuickAction(info.linkUrl, undefined, tabId);
        break;
      case MENU_HIGHLIGHT:
        void highlightSelectionAction(tabId, info.pageUrl ?? tab?.url, false);
        break;
      case MENU_HIGHLIGHT_NOTE:
        void highlightSelectionAction(tabId, info.pageUrl ?? tab?.url, true);
        break;
    }
  });

  chrome.commands.onCommand.addListener((command, tab) => {
    void (async () => {
      const targetTab = tab ?? (await getActiveTab());
      if (!targetTab) return;
      if (command === 'save-page') {
        await saveUrlQuickAction(targetTab.url, targetTab.title, targetTab.id);
      } else if (command === 'highlight-selection') {
        await highlightSelectionAction(targetTab.id, targetTab.url, false);
      }
    })();
  });

  // 3. Register typed internal extension messaging handlers synchronously at SW top level
  onMessage('getAuthStatus', async () => {
    const [session, queue] = await Promise.all([
      authSessionStorage.getValue(),
      retryQueueStorage.getValue(),
    ]);
    return {
      authenticated: Boolean(session?.access_token),
      userEmail: session?.user_email ?? null,
      scopes: session?.scopes ?? [],
      pendingRetries: queue.length,
    };
  });

  onMessage('startOAuthSignIn', async () => {
    try {
      const { authorizeUrl } = await createOAuthAuthorizationRequest(chrome.runtime.id);
      await chrome.tabs.create({ url: authorizeUrl });
      return { ok: true, authorizeUrl };
    } catch (err) {
      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to launch sign-in tab.',
      };
    }
  });

  onMessage('signOut', async () => {
    const session = await authSessionStorage.getValue();
    if (session?.access_token) {
      try {
        await revokeOAuthToken(session.access_token);
      } catch {
        // Always complete local sign-out even if server revoke fails
      }
    }
    await handleAuthInvalidation(unregisterAutoRestoreContentScript);
    return { ok: true };
  });

  onMessage('saveAndLookupCurrentPage', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    const check = checkUrlRestrictions(data.url);
    if (!check.allowed) {
      return {
        ok: false,
        error: check.message,
        normalizedUrl: data.url,
        libraryItemId: null,
        articleId: null,
        visibilityZone: 'public',
        state: 'queue',
        deduplicated: false,
        tags: [],
        note: '',
        highlights: [],
        readerUrl: null,
      };
    }

    if (!session?.access_token) {
      return {
        ok: false,
        authExpired: true,
        error: 'Not signed in.',
        normalizedUrl: check.normalizedUrl,
        libraryItemId: null,
        articleId: null,
        visibilityZone: 'public',
        state: 'queue',
        deduplicated: false,
        tags: [],
        note: '',
        highlights: [],
        readerUrl: null,
      };
    }

    const idempotencyKey = createIdempotencyKey('ext');
    const importBody = {
      url: check.normalizedUrl,
      capture_mode: 'url_only' as const,
      page_title: data.title ?? null,
    };

    try {
      const importRes = await submitExtensionImport(
        session.access_token,
        importBody,
        idempotencyKey,
      );

      let lookupData = null;
      try {
        lookupData = await lookupExtensionUrl(session.access_token, check.normalizedUrl);
      } catch (lookupErr) {
        if (lookupErr instanceof ApiError && lookupErr.isAuthError) {
          throw lookupErr;
        }
        // Fallback cleanly to cached lookup if lookup endpoint hiccups
        lookupData = await getCachedLookup(check.normalizedUrl);
      }

      const libraryItemId = importRes.data.library_item_id ?? lookupData?.library_item_id ?? null;
      const articleId = importRes.data.article_id ?? lookupData?.article_id ?? null;
      const state = lookupData?.state ?? importRes.data.state ?? 'queue';
      const tags = lookupData?.tags ?? [];
      const note = lookupData?.note ?? '';
      const highlights = lookupData?.highlights ?? [];
      const deduplicated = importRes.status === 200 || Boolean(importRes.data.deduplicated);
      const visibilityZone = importRes.data.visibility_zone ?? 'public';

      await putCachedLookup({
        normalized_url: check.normalizedUrl,
        library_item_id: libraryItemId,
        article_id: articleId,
        state,
        visibility_zone: visibilityZone,
        tags,
        note,
        highlights,
        updated_at: Date.now(),
      });

      // Restore any persisted highlights onto the active tab immediately while activeTab is granted
      if (typeof data.tabId === 'number' && highlights.length > 0) {
        void sendTabCommand(data.tabId, {
          type: 'READERPOD_RESTORE_HIGHLIGHTS',
          highlights,
        });
      }

      return {
        ok: true,
        normalizedUrl: check.normalizedUrl,
        libraryItemId,
        articleId,
        importStatus: importRes.data.import_status,
        visibilityZone,
        state,
        deduplicated,
        tags,
        note,
        highlights,
        readerUrl: libraryItemId ? buildItemReaderUrl(libraryItemId) : null,
      };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return {
          ok: false,
          authExpired: failure.authExpired,
          error: failure.message,
          normalizedUrl: check.normalizedUrl,
          libraryItemId: null,
          articleId: null,
          visibilityZone: 'public',
          state: 'queue',
          deduplicated: false,
          tags: [],
          note: '',
          highlights: [],
          readerUrl: null,
        };
      }

      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem({ kind: 'import', body: importBody }, idempotencyKey, err.retryAfterMs);
        const cached = await getCachedLookup(check.normalizedUrl);
        return {
          ok: true,
          queued: true,
          normalizedUrl: check.normalizedUrl,
          libraryItemId: cached?.library_item_id ?? null,
          articleId: cached?.article_id ?? null,
          visibilityZone: cached?.visibility_zone ?? 'public',
          state: cached?.state ?? 'queue',
          deduplicated: false,
          tags: cached?.tags ?? [],
          note: cached?.note ?? '',
          highlights: cached?.highlights ?? [],
          readerUrl: cached?.library_item_id ? buildItemReaderUrl(cached.library_item_id) : null,
        };
      }

      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to save page.',
        normalizedUrl: check.normalizedUrl,
        libraryItemId: null,
        articleId: null,
        visibilityZone: 'public',
        state: 'queue',
        deduplicated: false,
        tags: [],
        note: '',
        highlights: [],
        readerUrl: null,
      };
    }
  });

  onMessage('updateSavedItem', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return { ok: false, authExpired: true, error: 'Not signed in.' };
    }

    const normalizedUrl = normalizeUrl(data.url);
    const cached = await getCachedLookup(normalizedUrl);
    let targetItemId = data.libraryItemId ?? cached?.library_item_id ?? null;

    if (!targetItemId) {
      try {
        const lookedUp = await lookupExtensionUrl(session.access_token, normalizedUrl);
        targetItemId = lookedUp.library_item_id;
      } catch (err) {
        if (err instanceof ApiError && err.isAuthError) {
          const failure = await handleApiFailure(err);
          return { ok: false, authExpired: failure.authExpired, error: failure.message };
        }
      }
    }

    const patchBody = {
      ...(data.tags !== undefined ? { tags: data.tags } : {}),
      ...(data.note !== undefined ? { note: data.note } : {}),
      ...(data.state !== undefined ? { state: data.state } : {}),
    };

    if (targetItemId) {
      try {
        const updated = await updateExtensionLibraryItem(
          session.access_token,
          targetItemId,
          patchBody,
        );
        await putCachedLookup({
          normalized_url: normalizedUrl,
          library_item_id: updated.library_item_id,
          article_id: updated.article_id,
          state: updated.state,
          visibility_zone: cached?.visibility_zone ?? 'public',
          tags: updated.tags,
          note: updated.note,
          highlights: cached?.highlights ?? [],
          updated_at: Date.now(),
        });

        return {
          ok: true,
          libraryItemId: updated.library_item_id,
          state: updated.state,
          tags: updated.tags,
          note: updated.note,
          visibilityZone: cached?.visibility_zone ?? 'public',
        };
      } catch (err) {
        if (err instanceof ApiError && err.isAuthError) {
          const failure = await handleApiFailure(err);
          return { ok: false, authExpired: failure.authExpired, error: failure.message };
        }
        if (err instanceof ApiError && err.isRetryable) {
          await enqueueRetryItem(
            { kind: 'item_update', libraryItemId: targetItemId, body: patchBody },
            createIdempotencyKey('ext_item_upd'),
            err.retryAfterMs,
          );
          return { ok: true, queued: true, libraryItemId: targetItemId };
        }
        return { ok: false, error: err instanceof Error ? err.message : 'Failed to update item.' };
      }
    }

    // Fallback only if item was never created yet (e.g. initial save occurred offline)
    const idempotencyKey = createIdempotencyKey('ext_upd');
    const importBody = {
      url: normalizedUrl,
      capture_mode: 'url_only' as const,
      page_title: data.title ?? null,
      ...patchBody,
    };

    try {
      const res = await submitExtensionImport(session.access_token, importBody, idempotencyKey);
      await putCachedLookup({
        normalized_url: normalizedUrl,
        library_item_id: res.data.library_item_id,
        article_id: res.data.article_id,
        state: data.state ?? res.data.state ?? cached?.state ?? 'queue',
        visibility_zone: res.data.visibility_zone ?? cached?.visibility_zone ?? 'public',
        tags: data.tags ?? cached?.tags ?? [],
        note: data.note ?? cached?.note ?? '',
        highlights: cached?.highlights ?? [],
        updated_at: Date.now(),
      });

      return {
        ok: true,
        libraryItemId: res.data.library_item_id,
        state: data.state ?? res.data.state ?? 'queue',
        tags: data.tags ?? cached?.tags ?? [],
        note: data.note ?? cached?.note ?? '',
        visibilityZone: res.data.visibility_zone,
      };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return { ok: false, authExpired: failure.authExpired, error: failure.message };
      }
      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem({ kind: 'import', body: importBody }, idempotencyKey, err.retryAfterMs);
        return { ok: true, queued: true };
      }
      return { ok: false, error: err instanceof Error ? err.message : 'Failed to update item.' };
    }
  });

  onMessage('captureAuthorizedDom', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return { ok: false, authExpired: true, error: 'Not signed in.' };
    }

    const check = checkUrlRestrictions(data.url);
    if (!check.allowed) {
      return { ok: false, error: check.message };
    }

    let captureResult: DomCaptureResult | null = null;
    try {
      await chrome.scripting.executeScript({
        target: { tabId: data.tabId },
        files: ['capture.js'],
      });
      const execResults = await chrome.scripting.executeScript({
        target: { tabId: data.tabId },
        func: () => {
          const fn = (window as unknown as { __readerpodCaptureSanitizedDom?: () => DomCaptureResult })
            .__readerpodCaptureSanitizedDom;
          return typeof fn === 'function' ? fn() : null;
        },
      });
      captureResult = (execResults[0]?.result as DomCaptureResult | null) ?? null;
    } catch (err) {
      return {
        ok: false,
        error:
          err instanceof Error
            ? `Could not access page content: ${err.message}`
            : 'Could not access page content on this tab.',
      };
    }

    if (!captureResult?.html) {
      return { ok: false, error: 'Page DOM snapshot was empty.' };
    }

    const idempotencyKey = createIdempotencyKey('ext_dom');
    const body = {
      url: check.normalizedUrl,
      capture_mode: 'authorized_dom' as const,
      page_title: captureResult.metadata.title || data.title || null,
      dom_html: captureResult.html,
      ...(data.tags !== undefined ? { tags: data.tags } : {}),
      ...(data.note !== undefined ? { note: data.note } : {}),
      ...(data.state !== undefined ? { state: data.state } : {}),
    };

    try {
      const res = await submitExtensionImport(session.access_token, body, idempotencyKey);
      const cached = await getCachedLookup(check.normalizedUrl);
      await putCachedLookup({
        normalized_url: check.normalizedUrl,
        library_item_id: res.data.library_item_id,
        article_id: res.data.article_id,
        state: data.state ?? res.data.state ?? cached?.state ?? 'queue',
        visibility_zone: 'private',
        tags: data.tags ?? cached?.tags ?? [],
        note: data.note ?? cached?.note ?? '',
        highlights: cached?.highlights ?? [],
        updated_at: Date.now(),
      });

      return {
        ok: true,
        libraryItemId: res.data.library_item_id,
        articleId: res.data.article_id,
        visibilityZone: res.data.visibility_zone ?? 'private',
        byteLength: captureResult.byteLength,
        truncated: captureResult.truncated,
        readerUrl: buildItemReaderUrl(res.data.library_item_id),
      };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return { ok: false, authExpired: failure.authExpired, error: failure.message };
      }
      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem({ kind: 'import', body }, idempotencyKey, err.retryAfterMs);
        return {
          ok: true,
          queued: true,
          visibilityZone: 'private',
          byteLength: captureResult.byteLength,
          truncated: captureResult.truncated,
        };
      }
      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to upload authorized page content.',
      };
    }
  });

  onMessage('getTabHighlighterState', async ({ data }) => {
    const [tabModes, autoRestore, matches] = await Promise.all([
      tabHighlighterModeStorage.getValue(),
      autoRestorePrefStorage.getValue(),
      resolveAutoRestoreMatches(),
    ]);
    return {
      highlighterMode: Boolean(tabModes[String(data.tabId)]),
      autoRestore: Boolean(autoRestore && matches),
      hasOptionalHostPermission: Boolean(matches),
    };
  });

  onMessage('setTabHighlighterMode', async ({ data }) => {
    const tabModes = await tabHighlighterModeStorage.getValue();
    const next = { ...tabModes, [String(data.tabId)]: data.enabled };
    await tabHighlighterModeStorage.setValue(next);

    const sent = await sendTabCommand(data.tabId, {
      type: 'READERPOD_SET_HIGHLIGHTER_MODE',
      enabled: data.enabled,
    });

    if (!sent) {
      return {
        ok: false,
        enabled: false,
        error: 'Could not enable Highlighter Mode on this tab.',
      };
    }
    return { ok: true, enabled: data.enabled };
  });

  onMessage('setAutoRestoreEnabled', async ({ data }) => {
    if (!data.enabled) {
      await autoRestorePrefStorage.setValue(false);
      await unregisterAutoRestoreContentScript();
      return { ok: true, enabled: false };
    }

    const matches = await resolveAutoRestoreMatches();
    if (!matches) {
      return {
        ok: false,
        enabled: false,
        error: 'Host permission is required to auto-restore highlights on revisit.',
      };
    }

    await autoRestorePrefStorage.setValue(true);
    const registered = await syncAutoRestoreRegistration();
    return {
      ok: registered,
      enabled: registered,
      error: registered ? undefined : 'Could not register highlight auto-restore script.',
    };
  });

  onMessage('createHighlight', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return { ok: false, authExpired: true, error: 'Not signed in.' };
    }

    const check = checkUrlRestrictions(data.url);
    if (!check.allowed) {
      return { ok: false, error: check.message };
    }

    const idempotencyKey = createIdempotencyKey('ext_hl');
    let resolvedLibraryItemId = data.library_item_id ?? null;
    if (!resolvedLibraryItemId) {
      const cached = await getCachedLookup(check.normalizedUrl);
      if (cached?.library_item_id) {
        resolvedLibraryItemId = cached.library_item_id;
      }
    }

    // Ensure unsaved public URLs go through POST /v1/extended/extensions/imports (Edge Defuddle SSOT)
    // BEFORE creating the highlight so canonical markdown_v1 blocks exist in R2 even when
    // DISABLE_DJANGO_PUBLIC_WEB_SCRAPING=true, enabling exact locator anchoring.
    const importBody = !resolvedLibraryItemId
      ? {
          url: check.normalizedUrl,
          capture_mode: 'url_only' as const,
          page_title: data.page_title ?? null,
        }
      : null;

    if (importBody) {
      const saveKey = createIdempotencyKey('ext_hl_save');
      try {
        const saved = await submitExtensionImport(session.access_token, importBody, saveKey);
        resolvedLibraryItemId = saved.data.library_item_id;
        await putCachedLookup({
          normalized_url: check.normalizedUrl,
          library_item_id: saved.data.library_item_id,
          article_id: saved.data.article_id,
          state: saved.data.state ?? 'queue',
          visibility_zone: saved.data.visibility_zone,
          tags: [],
          note: '',
          highlights: [],
          updated_at: Date.now(),
        });
      } catch (err) {
        if (err instanceof ApiError && err.isAuthError) {
          const failure = await handleApiFailure(err);
          return { ok: false, authExpired: failure.authExpired, error: failure.message };
        }
        if (err instanceof ApiError && err.isRetryable) {
          const queuedBody = {
            ...data,
            url: check.normalizedUrl,
            color: data.color ?? ('yellow' as const),
          };
          await enqueueRetryItem({ kind: 'import', body: importBody }, saveKey, err.retryAfterMs);
          await enqueueRetryItem(
            { kind: 'highlight_create', body: queuedBody },
            idempotencyKey,
            err.retryAfterMs,
          );
          return { ok: true, queued: true };
        }
        // Non-fatal fallback: continue to /highlights if pre-save failed with a non-auth/non-retryable error
      }
    }

    const body = {
      ...data,
      url: check.normalizedUrl,
      ...(resolvedLibraryItemId ? { library_item_id: resolvedLibraryItemId } : {}),
      color: data.color ?? ('yellow' as const),
    };

    try {
      const res = await createExtensionHighlight(session.access_token, body, idempotencyKey);
      const existingCache = await getCachedLookup(check.normalizedUrl);
      if (existingCache) {
        await updateCachedHighlights(check.normalizedUrl, (prev) => [
          ...prev.filter((h) => h.id !== res.data.highlight.id),
          res.data.highlight,
        ]);
      } else {
        await putCachedLookup({
          normalized_url: check.normalizedUrl,
          library_item_id: res.data.library_item_id,
          article_id: res.data.article_id,
          state: 'queue',
          tags: [],
          note: '',
          highlights: [res.data.highlight],
          updated_at: Date.now(),
        });
      }

      return {
        ok: true,
        highlight: res.data.highlight,
        libraryItemId: res.data.library_item_id,
        articleId: res.data.article_id,
      };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return { ok: false, authExpired: failure.authExpired, error: failure.message };
      }
      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem(
          { kind: 'highlight_create', body },
          idempotencyKey,
          err.retryAfterMs,
        );
        return { ok: true, queued: true };
      }
      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to save highlight.',
      };
    }
  });

  onMessage('updateHighlight', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return { ok: false, authExpired: true, error: 'Not signed in.' };
    }

    const body = {
      ...(data.note_body !== undefined ? { note_body: data.note_body } : {}),
      ...(data.color !== undefined ? { color: data.color } : {}),
    };

    try {
      const updated = await updateExtensionHighlight(
        session.access_token,
        data.highlightId,
        body,
      );
      if (data.url) {
        try {
          const norm = normalizeUrl(data.url);
          await updateCachedHighlights(norm, (prev) =>
            prev.map((h) => (h.id === data.highlightId ? updated : h)),
          );
        } catch {
          // Ignore invalid URL
        }
      }
      return { ok: true, highlight: updated };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return { ok: false, authExpired: failure.authExpired, error: failure.message };
      }
      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem(
          {
            kind: 'highlight_update',
            highlightId: data.highlightId,
            body,
          },
          createIdempotencyKey('ext_hl_upd'),
          err.retryAfterMs,
        );
        return { ok: true, queued: true };
      }
      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to update highlight.',
      };
    }
  });

  onMessage('deleteHighlight', async ({ data }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return { ok: false, authExpired: true, error: 'Not signed in.' };
    }

    try {
      await deleteExtensionHighlight(session.access_token, data.highlightId);
      if (data.url) {
        try {
          const norm = normalizeUrl(data.url);
          await updateCachedHighlights(norm, (prev) =>
            prev.filter((h) => h.id !== data.highlightId),
          );
        } catch {
          // Ignore invalid URL
        }
      }
      return { ok: true };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        const failure = await handleApiFailure(err);
        return { ok: false, authExpired: failure.authExpired, error: failure.message };
      }
      if (err instanceof ApiError && err.isRetryable) {
        await enqueueRetryItem(
          { kind: 'highlight_delete', highlightId: data.highlightId },
          createIdempotencyKey('ext_hl_del'),
          err.retryAfterMs,
        );
        return { ok: true, queued: true };
      }
      return {
        ok: false,
        error: err instanceof Error ? err.message : 'Failed to delete highlight.',
      };
    }
  });

  onMessage('restoreHighlightsForPage', async ({ data, sender }) => {
    const session = await authSessionStorage.getValue();
    if (!session?.access_token) {
      return {
        ok: true,
        authenticated: false,
        highlights: [],
        libraryItemId: null,
        highlighterMode: false,
      };
    }

    const check = checkUrlRestrictions(data.url);
    if (!check.allowed) {
      return {
        ok: false,
        authenticated: true,
        highlights: [],
        libraryItemId: null,
        highlighterMode: false,
      };
    }

    const tabModes = await tabHighlighterModeStorage.getValue();
    const senderTabId = sender.tab?.id;
    const highlighterMode =
      typeof senderTabId === 'number' ? Boolean(tabModes[String(senderTabId)]) : false;

    try {
      const lookup = await lookupExtensionUrl(session.access_token, check.normalizedUrl);
      if (lookup.saved) {
        await putCachedLookup({
          normalized_url: check.normalizedUrl,
          library_item_id: lookup.library_item_id,
          article_id: lookup.article_id,
          state: lookup.state,
          tags: lookup.tags,
          note: lookup.note,
          highlights: lookup.highlights,
          updated_at: Date.now(),
        });
      }
      return {
        ok: true,
        authenticated: true,
        highlights: lookup.highlights ?? [],
        libraryItemId: lookup.library_item_id,
        highlighterMode,
      };
    } catch (err) {
      if (err instanceof ApiError && err.isAuthError) {
        await handleAuthInvalidation(unregisterAutoRestoreContentScript);
        return {
          ok: false,
          authenticated: false,
          highlights: [],
          libraryItemId: null,
          highlighterMode: false,
        };
      }
      const cached = await getCachedLookup(check.normalizedUrl);
      return {
        ok: true,
        authenticated: true,
        highlights: cached?.highlights ?? [],
        libraryItemId: cached?.library_item_id ?? null,
        highlighterMode,
      };
    }
  });
});
