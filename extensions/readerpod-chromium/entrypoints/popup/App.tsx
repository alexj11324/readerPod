import { useEffect, useRef, useState } from 'preact/hooks';
import { sendMessage } from '../../lib/messaging';
import { checkUrlRestrictions, type UrlCheckResult } from '../../lib/url';
import { IconArcSpinner, IconCheck, IconCross } from './icons';

declare const __READERPOD_TEST_MODE__: boolean | undefined;

interface ActiveTabInfo {
  id: number;
  url: string;
  title: string;
}

type QueuePopupState = 'saving' | 'saved' | 'already_saved' | 'failed';

async function resolveTargetTab(): Promise<ActiveTabInfo | null> {
  if (typeof __READERPOD_TEST_MODE__ !== 'undefined' && __READERPOD_TEST_MODE__) {
    const params = new URLSearchParams(window.location.search);
    const targetTabIdRaw = params.get('targetTabId');
    if (targetTabIdRaw && /^\d+$/.test(targetTabIdRaw)) {
      try {
        const tab = await chrome.tabs.get(Number.parseInt(targetTabIdRaw, 10));
        if (tab.id !== undefined) {
          return {
            id: tab.id,
            url: tab.url ?? '',
            title: tab.title ?? '',
          };
        }
      } catch {
        // Fall through to standard active tab query
      }
    }
  }

  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    const tab = tabs[0];
    if (!tab || tab.id === undefined) return null;
    return {
      id: tab.id,
      url: tab.url ?? '',
      title: tab.title ?? '',
    };
  } catch {
    return null;
  }
}

/**
 * Pure Matter × Cosmos monochrome 2-state Queue confirmation popover:
 * - State 1: Saved to Queue (or Already in Queue)
 * - State 2: Can't save this page
 * Crisp pure canvas, generous whitespace, zero color noise, zero engineering leaks.
 */
export function App() {
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authenticated, setAuthenticated] = useState(false);
  const [launchingSignIn, setLaunchingSignIn] = useState(false);
  const [tabInfo, setTabInfo] = useState<ActiveTabInfo | null>(null);
  const [urlCheck, setUrlCheck] = useState<UrlCheckResult | null>(null);
  const [popupState, setPopupState] = useState<QueuePopupState>('saving');

  const autoSaveStartedRef = useRef(false);

  const loadSessionAndTab = async () => {
    setLoadingAuth(true);
    try {
      const [session, activeTab] = await Promise.all([
        sendMessage('getAuthStatus', undefined),
        resolveTargetTab(),
      ]);

      setAuthenticated(session.authenticated);
      setTabInfo(activeTab);

      if (activeTab) {
        const check = checkUrlRestrictions(activeTab.url);
        setUrlCheck(check);
        if (!check.allowed) {
          setPopupState('failed');
        }
      } else {
        setUrlCheck({
          allowed: false,
          reason: 'empty',
          message: '',
        });
        setPopupState('failed');
      }
    } catch {
      setAuthenticated(false);
    } finally {
      setLoadingAuth(false);
    }
  };

  useEffect(() => {
    void loadSessionAndTab();
  }, []);

  useEffect(() => {
    const onFocus = () => {
      if (!authenticated) {
        void loadSessionAndTab();
      }
    };
    window.addEventListener('focus', onFocus);
    return () => window.removeEventListener('focus', onFocus);
  }, [authenticated]);

  useEffect(() => {
    if (!authenticated || !tabInfo || !urlCheck?.allowed) return;
    if (autoSaveStartedRef.current) return;
    autoSaveStartedRef.current = true;

    let cancelled = false;
    setPopupState('saving');

    void (async () => {
      const res = await sendMessage('saveAndLookupCurrentPage', {
        tabId: tabInfo.id,
        url: tabInfo.url,
        title: tabInfo.title,
      });
      if (cancelled) return;

      if (res.authExpired) {
        setAuthenticated(false);
        autoSaveStartedRef.current = false;
        return;
      }

      if (!res.ok) {
        setPopupState('failed');
        return;
      }

      setPopupState(res.deduplicated ? 'already_saved' : 'saved');
    })();

    return () => {
      cancelled = true;
    };
  }, [authenticated, tabInfo, urlCheck]);

  const handleSignIn = async () => {
    setLaunchingSignIn(true);
    try {
      await sendMessage('startOAuthSignIn', undefined);
    } finally {
      setLaunchingSignIn(false);
    }
  };

  if (loadingAuth) {
    return (
      <main class="px-6 py-8 flex flex-col items-center justify-center text-center bg-[var(--rp-surface)]">
        <IconArcSpinner class="w-8 h-8 text-[var(--rp-ink)]" />
      </main>
    );
  }

  // Signed-Out Popover — pure monochrome matching ReaderPod's obsidian App Icon
  if (!authenticated) {
    return (
      <main
        class="px-5 py-6 flex flex-col items-center text-center bg-[var(--rp-surface)]"
        data-testid="popup-signed-out"
      >
        <img
          src="/icons/icon-128.png"
          alt="ReaderPod"
          class="h-10 w-10 rounded-[10px] select-none"
        />

        <h1 class="mt-3 text-[15px] font-semibold tracking-[-0.02em] text-[var(--rp-ink)]">
          ReaderPod
        </h1>

        <button
          type="button"
          disabled={launchingSignIn}
          onClick={handleSignIn}
          data-testid="oauth-signin-btn"
          class="mt-4 h-9 w-full rounded-full bg-[var(--rp-btn-bg)] hover:bg-[var(--rp-btn-hover)] text-[var(--rp-btn-fg)] font-medium text-[12.5px] tracking-[-0.01em] flex items-center justify-center transition active:scale-[0.98] cursor-pointer disabled:opacity-55"
        >
          {launchingSignIn ? 'Opening…' : 'Sign in with ReaderPod'}
        </button>
      </main>
    );
  }

  // State 2: Can't save this page (soft neutral circle + crisp geometric ×)
  if (!urlCheck?.allowed || popupState === 'failed') {
    const isRestricted = !urlCheck?.allowed;
    return (
      <main
        class="px-6 py-7 flex flex-col items-center text-center bg-[var(--rp-surface)]"
        data-testid={isRestricted ? 'popup-restricted-url' : 'popup-failed'}
      >
        <span
          aria-hidden="true"
          class="rp-mark-enter h-10 w-10 rounded-full bg-[var(--rp-muted-circle)] border border-[var(--rp-ring)] text-[var(--rp-ink-muted)] inline-flex items-center justify-center"
        >
          <IconCross class="w-[19px] h-[19px]" />
        </span>

        <h1
          data-testid="save-status-banner"
          class="mt-3.5 text-[14px] font-medium tracking-[-0.015em] leading-snug text-[var(--rp-ink)]"
        >
          Can’t save this page
        </h1>
      </main>
    );
  }

  // State 1: Saved to Queue (Cosmos-style pure obsidian circle + crisp check)
  const isSaving = popupState === 'saving';
  const headline = isSaving
    ? 'Saving…'
    : popupState === 'already_saved'
      ? 'Already in Queue'
      : 'Saved to Queue';

  return (
    <main
      class="px-6 py-7 flex flex-col items-center text-center bg-[var(--rp-surface)]"
      data-testid="popup-saved"
    >
      {isSaving ? (
        <span class="h-10 w-10 inline-flex items-center justify-center">
          <IconArcSpinner class="w-8 h-8 text-[var(--rp-ink)]" />
        </span>
      ) : (
        <span
          aria-hidden="true"
          class="rp-mark-enter h-10 w-10 rounded-full bg-[var(--rp-btn-bg)] text-[var(--rp-btn-fg)] inline-flex items-center justify-center"
        >
          <IconCheck class="w-[21px] h-[21px]" />
        </span>
      )}

      <h1
        data-testid="save-status-banner"
        class="mt-3.5 text-[14px] font-semibold tracking-[-0.02em] leading-snug text-[var(--rp-ink)]"
      >
        {headline}
      </h1>
    </main>
  );
}
