import { useEffect, useRef, useState } from 'preact/hooks';
import { browser } from '@wxt-dev/browser';
import { getWebAppOrigin, isStagingMode } from '../../lib/config';
import { sendMessage } from '../../lib/messaging';
import type { ExtensionHighlight, ItemState } from '../../lib/types';
import { checkUrlRestrictions, type UrlCheckResult } from '../../lib/url';
import {
  IconAlertCircle,
  IconArchive,
  IconArrowLeft,
  IconArrowRight,
  IconArrowUpRight,
  IconCheck,
  IconClose,
  IconCloudOff,
  IconHighlighter,
  IconLock,
  IconPageCapture,
  IconPageFallback,
  IconPlus,
  IconSettings,
} from './icons';

declare const __READERPOD_TEST_MODE__: boolean | undefined;

interface ActiveTabInfo {
  id: number;
  url: string;
  title: string;
  favIconUrl: string | null;
}

type SaveBannerKind =
  | 'saving'
  | 'saved_queue'
  | 'already_queue'
  | 'saved_private'
  | 'archived'
  | 'queued_offline'
  | 'error';

function sanitizeFaviconUrl(raw: string | undefined): string | null {
  if (!raw) return null;
  try {
    const parsed = new URL(raw);
    if (parsed.protocol === 'https:' || parsed.protocol === 'http:') {
      return parsed.href;
    }
    return null;
  } catch {
    return null;
  }
}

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
            favIconUrl: sanitizeFaviconUrl(tab.favIconUrl),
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
      favIconUrl: sanitizeFaviconUrl(tab.favIconUrl),
    };
  } catch {
    return null;
  }
}

function formatKb(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  const kb = bytes / 1024;
  return kb < 100 ? `${kb.toFixed(1)} KB` : `${Math.round(kb)} KB`;
}

export function App() {
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authenticated, setAuthenticated] = useState(false);
  const [userEmail, setUserEmail] = useState<string | null>(null);
  const [launchingSignIn, setLaunchingSignIn] = useState(false);
  const [authNotice, setAuthNotice] = useState<string | null>(null);

  const [tabInfo, setTabInfo] = useState<ActiveTabInfo | null>(null);
  const [urlCheck, setUrlCheck] = useState<UrlCheckResult | null>(null);
  const [faviconFailed, setFaviconFailed] = useState(false);

  const [bannerKind, setBannerKind] = useState<SaveBannerKind>('saving');
  const [bannerError, setBannerError] = useState<string | null>(null);
  const [libraryItemId, setLibraryItemId] = useState<string | null>(null);
  const [readerUrl, setReaderUrl] = useState<string | null>(null);
  const [itemState, setItemState] = useState<ItemState>('queue');
  const [visibilityZone, setVisibilityZone] = useState<'public' | 'private'>('public');

  const [tags, setTags] = useState<string[]>([]);
  const [tagInput, setTagInput] = useState('');
  const [tagsOpen, setTagsOpen] = useState(false);

  const [note, setNote] = useState('');
  const [savedNoteRef, setSavedNoteRef] = useState('');
  const [noteOpen, setNoteOpen] = useState(false);

  const [savingMeta, setSavingMeta] = useState(false);
  const [metaFeedback, setMetaFeedback] = useState<string | null>(null);

  const [capturingDom, setCapturingDom] = useState(false);
  const [capturedBytes, setCapturedBytes] = useState<number | null>(null);
  const [domError, setDomError] = useState<string | null>(null);

  const [highlights, setHighlights] = useState<ExtensionHighlight[]>([]);
  const [highlighterMode, setHighlighterMode] = useState(false);
  const [autoRestore, setAutoRestore] = useState(false);
  const [toggleError, setToggleError] = useState<string | null>(null);

  const [settingsOpen, setSettingsOpen] = useState(false);

  const autoSaveStartedRef = useRef(false);
  const tagInputRef = useRef<HTMLInputElement | null>(null);
  const noteTextareaRef = useRef<HTMLTextAreaElement | null>(null);
  const feedbackTimerRef = useRef<number | null>(null);

  const loadSessionAndTab = async () => {
    setLoadingAuth(true);
    try {
      const [status, tab] = await Promise.all([
        sendMessage('getAuthStatus'),
        resolveTargetTab(),
      ]);
      setAuthenticated(status.authenticated);
      setUserEmail(status.userEmail);
      setTabInfo(tab);
      setFaviconFailed(false);

      if (tab) {
        setUrlCheck(checkUrlRestrictions(tab.url));
        if (status.authenticated) {
          const hlState = await sendMessage('getTabHighlighterState', { tabId: tab.id });
          setHighlighterMode(hlState.highlighterMode);
          setAutoRestore(hlState.autoRestore);
        }
      } else {
        setUrlCheck(checkUrlRestrictions(null));
      }
    } catch {
      setAuthenticated(false);
    } finally {
      setLoadingAuth(false);
    }
  };

  useEffect(() => {
    void loadSessionAndTab();
    return () => {
      if (feedbackTimerRef.current !== null) {
        window.clearTimeout(feedbackTimerRef.current);
      }
    };
  }, []);

  // Auto-focus inline editors when expanded via progressive disclosure
  useEffect(() => {
    if (tagsOpen) {
      tagInputRef.current?.focus();
    }
  }, [tagsOpen]);

  useEffect(() => {
    if (noteOpen) {
      const el = noteTextareaRef.current;
      if (el) {
        el.focus();
        el.setSelectionRange(el.value.length, el.value.length);
      }
    }
  }, [noteOpen]);

  // Escape closes Preferences sub-view cleanly without dismissing the extension popup
  useEffect(() => {
    if (!settingsOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        setSettingsOpen(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [settingsOpen]);

  // Auto-save immediately on popup open when signed in on a valid http(s) tab
  useEffect(() => {
    if (loadingAuth || !authenticated || !tabInfo || !urlCheck?.allowed) return;
    if (autoSaveStartedRef.current) return;
    autoSaveStartedRef.current = true;

    setBannerKind('saving');
    setBannerError(null);

    void sendMessage('saveAndLookupCurrentPage', {
      tabId: tabInfo.id,
      url: tabInfo.url,
      title: tabInfo.title,
    }).then((res) => {
      if (res.authExpired) {
        setAuthenticated(false);
        setUserEmail(null);
        setAuthNotice('Your session expired. Sign in with ReaderPod to continue.');
        autoSaveStartedRef.current = false;
        return;
      }

      if (!res.ok) {
        setBannerKind('error');
        setBannerError(res.error ?? 'Could not save this page.');
        return;
      }

      setLibraryItemId(res.libraryItemId);
      setReaderUrl(res.readerUrl);
      setItemState(res.state);
      setVisibilityZone(res.visibilityZone);
      setTags(res.tags);
      setNote(res.note);
      setSavedNoteRef(res.note);
      setHighlights(res.highlights);

      if (res.queued) {
        setBannerKind('queued_offline');
      } else if (res.visibilityZone === 'private') {
        setBannerKind('saved_private');
      } else if (res.state === 'archive') {
        setBannerKind('archived');
      } else if (res.deduplicated) {
        setBannerKind('already_queue');
      } else {
        setBannerKind('saved_queue');
      }
    });
  }, [loadingAuth, authenticated, tabInfo, urlCheck]);

  const showTransientFeedback = (message: string) => {
    if (feedbackTimerRef.current !== null) {
      window.clearTimeout(feedbackTimerRef.current);
    }
    setMetaFeedback(message);
    feedbackTimerRef.current = window.setTimeout(() => {
      setMetaFeedback(null);
      feedbackTimerRef.current = null;
    }, 1800);
  };

  const handleSignIn = async () => {
    setLaunchingSignIn(true);
    setAuthNotice(null);
    try {
      const res = await sendMessage('startOAuthSignIn');
      if (!res.ok) {
        setAuthNotice(res.error ?? 'Could not start OAuth sign-in.');
      }
    } catch {
      setAuthNotice('Could not reach the extension background worker.');
    } finally {
      setLaunchingSignIn(false);
    }
  };

  const handleSignOut = async () => {
    await sendMessage('signOut');
    setAuthenticated(false);
    setUserEmail(null);
    setSettingsOpen(false);
    autoSaveStartedRef.current = false;
    setAuthNotice(null);
  };

  const persistMetadata = async (patch: {
    tags?: string[];
    note?: string;
    state?: 'queue' | 'archive';
  }) => {
    if (!tabInfo) return;
    setSavingMeta(true);
    setMetaFeedback(null);

    const res = await sendMessage('updateSavedItem', {
      libraryItemId,
      url: tabInfo.url,
      title: tabInfo.title,
      ...patch,
    });

    setSavingMeta(false);
    if (res.authExpired) {
      setAuthenticated(false);
      setUserEmail(null);
      setSettingsOpen(false);
      setAuthNotice('Your session expired. Sign in again.');
      return;
    }
    if (!res.ok) {
      showTransientFeedback(res.error ?? 'Update failed');
      return;
    }
    if (res.libraryItemId) {
      setLibraryItemId(res.libraryItemId);
    }
    if (res.tags !== undefined) {
      setTags(res.tags);
    }
    if (res.note !== undefined) {
      setNote(res.note);
      setSavedNoteRef(res.note);
    } else if (patch.note !== undefined) {
      setSavedNoteRef(patch.note);
    }
    if (patch.state !== undefined) {
      setItemState(patch.state);
      setBannerKind(
        patch.state === 'archive'
          ? 'archived'
          : visibilityZone === 'private'
            ? 'saved_private'
            : 'saved_queue',
      );
    }
    showTransientFeedback(res.queued ? 'Queued offline' : 'Saved');
  };

  const addTagFromInput = (collapseIfEmpty = false) => {
    const cleaned = tagInput
      .split(',')
      .map((t) => t.trim().toLowerCase())
      .filter((t) => t.length > 0 && t.length <= 40);

    if (cleaned.length === 0) {
      setTagInput('');
      if (collapseIfEmpty) {
        setTagsOpen(false);
      }
      return;
    }

    const merged = Array.from(new Set([...tags, ...cleaned]));
    setTags(merged);
    setTagInput('');
    if (merged.length !== tags.length) {
      void persistMetadata({ tags: merged, note });
    }
  };

  const removeTag = (tagToRemove: string) => {
    const next = tags.filter((t) => t !== tagToRemove);
    setTags(next);
    void persistMetadata({ tags: next, note });
  };

  const handleToggleArchive = () => {
    const nextState: 'queue' | 'archive' = itemState === 'archive' ? 'queue' : 'archive';
    void persistMetadata({ tags, note, state: nextState });
  };

  const handleSaveNote = () => {
    if (note === savedNoteRef) return;
    void persistMetadata({ tags, note });
  };

  const handleCaptureAuthorizedDom = async () => {
    if (!tabInfo || capturingDom) return;
    setCapturingDom(true);
    setDomError(null);

    const res = await sendMessage('captureAuthorizedDom', {
      tabId: tabInfo.id,
      url: tabInfo.url,
      title: tabInfo.title,
      tags,
      note,
      state: itemState === 'archive' ? 'archive' : 'queue',
    });

    setCapturingDom(false);
    if (res.authExpired) {
      setAuthenticated(false);
      setUserEmail(null);
      setSettingsOpen(false);
      setAuthNotice('Your session expired. Sign in again.');
      return;
    }
    if (!res.ok) {
      setDomError(res.error ?? 'Could not capture page content.');
      return;
    }

    setVisibilityZone('private');
    setBannerKind(res.queued ? 'queued_offline' : 'saved_private');
    if (res.libraryItemId) setLibraryItemId(res.libraryItemId);
    if (res.byteLength) setCapturedBytes(res.byteLength);
    if (res.readerUrl) setReaderUrl(res.readerUrl);
  };

  const handleToggleHighlighterMode = async () => {
    if (!tabInfo) return;
    setToggleError(null);
    const next = !highlighterMode;
    const res = await sendMessage('setTabHighlighterMode', {
      tabId: tabInfo.id,
      enabled: next,
    });
    if (!res.ok) {
      setToggleError(res.error ?? 'Could not toggle Highlighter.');
      return;
    }
    setHighlighterMode(res.enabled);
  };

  const handleToggleAutoRestore = async () => {
    setToggleError(null);
    const next = !autoRestore;

    if (next) {
      // Request optional_host_permissions cleanly within the popup click user gesture
      let originsToRequest = ['https://*/*', 'http://*/*'];
      if (typeof __READERPOD_TEST_MODE__ !== 'undefined' && __READERPOD_TEST_MODE__) {
        const isLocalTab = Boolean(
          tabInfo?.url &&
            (tabInfo.url.startsWith('http://127.0.0.1') ||
              tabInfo.url.startsWith('http://localhost')),
        );
        if (isLocalTab) {
          originsToRequest = ['http://127.0.0.1/*', 'http://localhost/*'];
        }
      }

      let granted = false;
      try {
        granted = await browser.permissions.contains({ origins: originsToRequest });
        if (!granted) {
          granted = await browser.permissions.request({ origins: originsToRequest });
        }
      } catch {
        granted = false;
      }

      if (!granted) {
        setToggleError(
          'Site permission declined. Highlights can still be restored when opening ReaderPod.',
        );
        return;
      }
    }

    const res = await sendMessage('setAutoRestoreEnabled', {
      enabled: next,
      tabId: tabInfo?.id,
    });
    if (!res.ok) {
      setToggleError(res.error ?? 'Could not update auto-restore setting.');
      return;
    }
    setAutoRestore(res.enabled);
  };

  const openUrlInNewTab = (href: string) => {
    void chrome.tabs.create({ url: href });
  };

  const staging = isStagingMode();

  // --- Initial Session Check ---
  if (loadingAuth) {
    return (
      <div class="px-4 py-8 flex items-center justify-center">
        <div class="flex items-center gap-2 text-[12.5px] text-zinc-500 dark:text-zinc-400">
          <span class="w-3.5 h-3.5 rounded-full border-[1.5px] border-zinc-300 dark:border-zinc-600 border-t-zinc-800 dark:border-t-zinc-100 animate-spin" />
          <span>Connecting…</span>
        </div>
      </div>
    );
  }

  // --- Signed-Out View (Pure OAuth 2.0 + PKCE — ZERO manual token input!) ---
  if (!authenticated) {
    const webHost = new URL(getWebAppOrigin()).host;
    return (
      <main class="px-5 py-5 flex flex-col gap-4" data-testid="popup-signed-out">
        <div class="space-y-2.5">
          <div class="flex items-center gap-2.5">
            <img
              src="/icons/icon-128.png"
              alt="ReaderPod"
              class="w-10 h-10 shrink-0"
            />
            <div class="flex items-baseline gap-2 min-w-0">
              <h1 class="text-[16px] font-semibold tracking-[-0.02em] text-[#111113] dark:text-[#F4F4F5] leading-tight">
                ReaderPod
              </h1>
              {staging && (
                <span class="text-[10.5px] font-medium text-zinc-500 dark:text-zinc-400">
                  Staging
                </span>
              )}
            </div>
          </div>
          <p class="text-[12.5px] text-zinc-500 dark:text-zinc-400 leading-snug">
            Save articles and highlight anywhere on the web.
          </p>
        </div>

        {authNotice && (
          <div
            role="alert"
            class="rounded-lg bg-amber-50 dark:bg-amber-950/35 px-3 py-2 text-[12px] leading-snug text-amber-800 dark:text-amber-200 ring-1 ring-amber-500/20"
          >
            {authNotice}
          </div>
        )}

        <div class="space-y-2.5">
          <button
            type="button"
            disabled={launchingSignIn}
            onClick={handleSignIn}
            data-testid="oauth-signin-btn"
            class="w-full h-10 px-4 rounded-full bg-[#111113] hover:bg-zinc-800 active:scale-[0.99] dark:bg-[#F4F4F5] dark:hover:bg-white text-white dark:text-[#111113] font-medium text-[13px] transition cursor-pointer disabled:opacity-60 inline-flex items-center justify-center gap-1.5"
          >
            <span>{launchingSignIn ? 'Opening ReaderPod…' : 'Sign in with ReaderPod'}</span>
            <IconArrowRight class="w-3.5 h-3.5" />
          </button>

          <p class="text-[11px] text-center text-zinc-500 dark:text-zinc-400">
            OAuth 2.0 + PKCE via {webHost}
          </p>
        </div>
      </main>
    );
  }

  // --- Restricted URL View (browser-internal / non-HTTP tabs) ---
  if (!urlCheck?.allowed) {
    return (
      <main class="flex flex-col" data-testid="popup-restricted-url">
        <header class="h-11 px-4 border-b border-black/[0.07] dark:border-white/[0.08] flex items-center justify-between gap-2">
          <div class="flex items-center gap-2 min-w-0">
            <img src="/icons/icon-48.png" alt="ReaderPod" class="w-5 h-5 shrink-0" />
            <span class="text-[13px] font-semibold tracking-[-0.015em] text-[#111113] dark:text-[#F4F4F5]">
              ReaderPod
            </span>
            {staging && (
              <span class="text-[10px] font-medium text-zinc-500 dark:text-zinc-400">
                Staging
              </span>
            )}
          </div>
          <button
            type="button"
            onClick={() => openUrlInNewTab(getWebAppOrigin())}
            class="inline-flex items-center gap-1 h-7 -mr-2 px-2 rounded-md text-[12px] font-medium text-zinc-600 hover:text-zinc-950 hover:bg-zinc-100 dark:text-zinc-300 dark:hover:text-white dark:hover:bg-white/[0.07] transition-colors cursor-pointer whitespace-nowrap"
          >
            <span>Open ReaderPod</span>
            <IconArrowUpRight class="w-3 h-3 opacity-75" />
          </button>
        </header>

        <section class="px-4 py-4 space-y-1">
          <div class="text-[13.5px] font-semibold tracking-[-0.01em] text-[#111113] dark:text-[#F4F4F5]">
            This page cannot be saved
          </div>
          <p class="text-[12px] leading-[1.5] text-zinc-500 dark:text-zinc-400">
            {urlCheck?.message ?? 'Open an http:// or https:// webpage to save or highlight it.'}
          </p>
        </section>

        <footer class="border-t border-black/[0.07] dark:border-white/[0.08] bg-zinc-50/70 dark:bg-white/[0.025] px-4 py-2.5 flex items-center justify-between gap-2 text-[12px]">
          <span
            class="truncate text-zinc-500 dark:text-zinc-400 min-w-0"
            data-testid="connected-email"
            title={userEmail || 'Connected'}
          >
            {userEmail || 'Connected'}
          </span>
          <button
            type="button"
            onClick={handleSignOut}
            data-testid="signout-btn"
            class="text-zinc-600 hover:text-red-600 dark:text-zinc-300 dark:hover:text-red-400 font-medium transition-colors cursor-pointer shrink-0"
          >
            Sign out
          </button>
        </footer>
      </main>
    );
  }

  // --- Preferences Sub-View (toggled via top-right gear button) ---
  if (settingsOpen) {
    return (
      <main class="flex flex-col rp-panel-enter" data-testid="popup-settings-view">
        <header class="h-11 px-4 border-b border-black/[0.07] dark:border-white/[0.08] grid grid-cols-[1fr_auto_1fr] items-center">
          <button
            type="button"
            onClick={() => setSettingsOpen(false)}
            data-testid="popup-settings-back-btn"
            class="justify-self-start inline-flex items-center gap-1 h-7 -ml-1.5 px-2 rounded-md text-[12px] font-medium text-zinc-600 hover:text-zinc-950 hover:bg-zinc-100 dark:text-zinc-300 dark:hover:text-white dark:hover:bg-white/[0.07] transition-colors cursor-pointer"
          >
            <IconArrowLeft class="w-3.5 h-3.5" />
            <span>Back</span>
          </button>
          <span class="text-[13px] font-semibold tracking-[-0.01em] text-[#111113] dark:text-[#F4F4F5]">
            Preferences
          </span>
          <div class="justify-self-end">
            {staging && (
              <span class="text-[10px] font-medium text-zinc-500 dark:text-zinc-400">
                Staging
              </span>
            )}
          </div>
        </header>

        <div class="divide-y divide-black/[0.07] dark:divide-white/[0.08]">
          {/* Row 1: Auto-restore highlights */}
          <div class="px-4 py-3.5 space-y-2">
            <div class="flex items-center justify-between gap-3">
              <div class="min-w-0">
                <div class="text-[13px] font-medium text-[#111113] dark:text-[#F4F4F5] leading-snug">
                  Auto-restore highlights
                </div>
                <div class="text-[11.5px] leading-[1.4] text-zinc-500 dark:text-zinc-400 mt-0.5">
                  Automatically paint highlights when revisiting saved pages
                </div>
              </div>
              <button
                type="button"
                role="switch"
                aria-checked={autoRestore}
                aria-label="Auto-restore highlights"
                data-testid="auto-restore-toggle"
                onClick={handleToggleAutoRestore}
                class={`relative inline-flex h-5 w-9 shrink-0 items-center rounded-full transition-colors duration-150 cursor-pointer ${
                  autoRestore ? 'bg-emerald-500' : 'bg-zinc-200 dark:bg-zinc-700'
                }`}
              >
                <span
                  class={`inline-block h-4 w-4 transform rounded-full bg-white shadow-xs transition-transform duration-150 ${
                    autoRestore ? 'translate-x-[18px]' : 'translate-x-[2px]'
                  }`}
                />
              </button>
            </div>
            {toggleError && (
              <p class="text-[11.5px] leading-snug text-amber-700 dark:text-amber-300">
                {toggleError}
              </p>
            )}
          </div>

          {/* Row 2: Account */}
          <div class="px-4 py-3 flex items-center justify-between gap-3">
            <div class="min-w-0 flex items-center gap-2">
              <span class="w-1.5 h-1.5 rounded-full bg-emerald-500 shrink-0" />
              <span
                class="text-[12.5px] font-medium text-[#111113] dark:text-[#F4F4F5] truncate"
                data-testid="connected-email"
                title={userEmail || 'Connected'}
              >
                {userEmail || 'Connected'}
              </span>
            </div>
            <button
              type="button"
              onClick={handleSignOut}
              data-testid="signout-btn"
              class="h-7 -mr-2 px-2 rounded-md text-[12px] font-medium text-zinc-600 hover:text-red-600 hover:bg-red-50 dark:text-zinc-300 dark:hover:text-red-400 dark:hover:bg-red-950/35 transition-colors cursor-pointer shrink-0"
            >
              Sign out
            </button>
          </div>

          {/* Row 3: Keyboard shortcuts */}
          <div class="px-4 py-3 bg-zinc-50/70 dark:bg-white/[0.025] space-y-1.5">
            <div class="flex items-center justify-between text-[12px]">
              <span class="text-zinc-500 dark:text-zinc-400">Save page</span>
              <kbd class="px-1.5 py-0.5 rounded-[5px] bg-white dark:bg-white/[0.07] border border-black/[0.09] dark:border-white/[0.1] text-[11px] font-mono text-zinc-600 dark:text-zinc-300">
                Alt+Shift+S
              </kbd>
            </div>
            <div class="flex items-center justify-between text-[12px]">
              <span class="text-zinc-500 dark:text-zinc-400">Toggle highlighter</span>
              <kbd class="px-1.5 py-0.5 rounded-[5px] bg-white dark:bg-white/[0.07] border border-black/[0.09] dark:border-white/[0.1] text-[11px] font-mono text-zinc-600 dark:text-zinc-300">
                Alt+Shift+H
              </kbd>
            </div>
          </div>
        </div>
      </main>
    );
  }

  // --- Signed-In Valid Webpage Popup (Single Continuous Surface) ---
  const statusContent = (() => {
    switch (bannerKind) {
      case 'saving':
        return {
          label: 'Saving…',
          textClass: 'text-zinc-500 dark:text-zinc-400',
          icon: (
            <span class="w-3 h-3 rounded-full border-[1.5px] border-zinc-300 dark:border-zinc-600 border-t-zinc-700 dark:border-t-zinc-200 animate-spin shrink-0" />
          ),
        };
      case 'saved_queue':
        return {
          label: 'Saved to Queue',
          textClass: 'text-[#111113] dark:text-[#F4F4F5]',
          icon: <IconCheck class="w-3.5 h-3.5 text-emerald-600 dark:text-emerald-400 shrink-0" />,
        };
      case 'already_queue':
        return {
          label: 'In Queue',
          textClass: 'text-[#111113] dark:text-[#F4F4F5]',
          icon: <IconCheck class="w-3.5 h-3.5 text-emerald-600 dark:text-emerald-400 shrink-0" />,
        };
      case 'saved_private':
        return {
          label: 'Saved privately',
          textClass: 'text-[#111113] dark:text-[#F4F4F5]',
          icon: <IconLock class="w-3.5 h-3.5 text-amber-600 dark:text-amber-400 shrink-0" />,
        };
      case 'archived':
        return {
          label: 'Archived',
          textClass: 'text-zinc-600 dark:text-zinc-300',
          icon: <IconArchive class="w-3.5 h-3.5 text-zinc-500 dark:text-zinc-400 shrink-0" />,
        };
      case 'queued_offline':
        return {
          label: 'Queued offline',
          textClass: 'text-zinc-700 dark:text-zinc-200',
          icon: <IconCloudOff class="w-3.5 h-3.5 text-amber-600 dark:text-amber-400 shrink-0" />,
        };
      case 'error':
        return {
          label: 'Save failed',
          textClass: 'text-red-600 dark:text-red-400',
          icon: <IconAlertCircle class="w-3.5 h-3.5 text-red-600 dark:text-red-400 shrink-0" />,
        };
    }
  })();

  const hasNote = note.trim().length > 0;
  const noteDirty = note !== savedNoteRef;
  const showCompactEmptyTriggers = tags.length === 0 && !tagsOpen && !hasNote && !noteOpen;

  return (
    <main class="flex flex-col" data-testid="popup-saved">
      {/* Zone 1: Quiet Top Bar */}
      <header class="h-11 px-4 border-b border-black/[0.07] dark:border-white/[0.08] flex items-center justify-between gap-2">
        <div class="flex items-center gap-2 min-w-0">
          <img src="/icons/icon-48.png" alt="ReaderPod" class="w-5 h-5 shrink-0" />
          <span
            data-testid="save-status-banner"
            class={`inline-flex items-center gap-1.5 text-[12.5px] font-medium whitespace-nowrap truncate ${statusContent.textClass}`}
          >
            {statusContent.icon}
            <span class="truncate">{statusContent.label}</span>
          </span>
          {staging && (
            <span class="text-[10px] font-medium text-zinc-500 dark:text-zinc-400 shrink-0">
              Staging
            </span>
          )}
        </div>

        <div class="flex items-center gap-0.5 -mr-1.5 shrink-0">
          {readerUrl && (
            <a
              href={readerUrl}
              onClick={(e) => {
                e.preventDefault();
                openUrlInNewTab(readerUrl);
              }}
              data-testid="open-in-readerpod-link"
              class="inline-flex items-center gap-1 h-7 px-2 rounded-md text-[12px] font-medium text-zinc-600 hover:text-zinc-950 hover:bg-zinc-100 dark:text-zinc-300 dark:hover:text-white dark:hover:bg-white/[0.07] transition-colors whitespace-nowrap"
            >
              <span>Open</span>
              <IconArrowUpRight class="w-3 h-3 opacity-75" />
            </a>
          )}
          <button
            type="button"
            onClick={() => setSettingsOpen(true)}
            data-testid="popup-settings-btn"
            aria-label="Preferences"
            title="Preferences"
            class="h-7 w-7 rounded-md inline-flex items-center justify-center text-zinc-500 hover:text-zinc-950 hover:bg-zinc-100 dark:text-zinc-400 dark:hover:text-white dark:hover:bg-white/[0.07] transition-colors cursor-pointer"
          >
            <IconSettings class="w-[15px] h-[15px]" />
          </button>
        </div>
      </header>

      {/* Zone 2: Clean Article Identity */}
      <section class="px-4 pt-3.5 pb-3">
        <div class="flex items-start gap-2.5">
          <div class="mt-[2px] w-4 h-4 shrink-0 rounded-[4px] overflow-hidden flex items-center justify-center">
            {tabInfo?.favIconUrl && !faviconFailed ? (
              <img
                src={tabInfo.favIconUrl}
                alt=""
                referrerPolicy="no-referrer"
                onError={() => setFaviconFailed(true)}
                class="w-4 h-4 object-contain"
              />
            ) : (
              <span class="w-4 h-4 rounded-[4px] bg-zinc-100 dark:bg-white/[0.07] text-zinc-400 dark:text-zinc-500 flex items-center justify-center">
                <IconPageFallback class="w-3 h-3" />
              </span>
            )}
          </div>
          <h1 class="text-[14px] font-semibold leading-[1.35] tracking-[-0.015em] text-[#111113] dark:text-[#F4F4F5] line-clamp-2 min-w-0 flex-1">
            {tabInfo?.title || urlCheck.hostname}
          </h1>
        </div>

        <div class="mt-1.5 pl-[26px] flex items-center flex-wrap gap-x-1.5 gap-y-0.5 text-[12px] text-zinc-500 dark:text-zinc-400">
          <span class="truncate max-w-[180px]">{urlCheck.hostname}</span>
          {visibilityZone === 'private' && (
            <>
              <span aria-hidden="true" class="text-zinc-300 dark:text-zinc-600">
                ·
              </span>
              <span class="shrink-0">Full page</span>
            </>
          )}
          {highlights.length > 0 && (
            <>
              <span aria-hidden="true" class="text-zinc-300 dark:text-zinc-600">
                ·
              </span>
              <span
                data-testid="highlight-count-pill"
                class="inline-flex items-center gap-1 shrink-0 font-medium text-[#855800] dark:text-[#FFE15D] tabular-nums"
              >
                <span class="w-1.5 h-1.5 rounded-full bg-amber-400 dark:bg-amber-300 shrink-0" />
                <span>
                  {highlights.length} {highlights.length === 1 ? 'highlight' : 'highlights'}
                </span>
              </span>
            </>
          )}
        </div>

        {bannerError && (
          <div class="mt-2.5 rounded-lg bg-red-50 dark:bg-red-950/35 px-2.5 py-1.5 text-[12px] text-red-700 dark:text-red-300 ring-1 ring-red-500/15">
            {bannerError}
          </div>
        )}
      </section>

      {/* Zone 3: Progressive Disclosure Tags & Note */}
      <section class="px-4 pb-3.5 space-y-2.5">
        {showCompactEmptyTriggers ? (
          <div class="flex items-center gap-1.5">
            <button
              type="button"
              onMouseDown={(e) => e.preventDefault()}
              onClick={() => setTagsOpen(true)}
              data-testid="expand-tags-btn"
              class="inline-flex items-center gap-1 h-7 px-2.5 rounded-md text-[12px] font-medium text-zinc-600 dark:text-zinc-300 bg-zinc-100/80 hover:bg-zinc-200/75 dark:bg-white/[0.06] dark:hover:bg-white/[0.1] hover:text-zinc-950 dark:hover:text-white transition-colors cursor-pointer"
            >
              <IconPlus class="w-3 h-3 opacity-75" />
              <span>Tag</span>
            </button>
            <button
              type="button"
              onMouseDown={(e) => e.preventDefault()}
              onClick={() => setNoteOpen(true)}
              data-testid="expand-note-btn"
              class="inline-flex items-center gap-1 h-7 px-2.5 rounded-md text-[12px] font-medium text-zinc-600 dark:text-zinc-300 bg-zinc-100/80 hover:bg-zinc-200/75 dark:bg-white/[0.06] dark:hover:bg-white/[0.1] hover:text-zinc-950 dark:hover:text-white transition-colors cursor-pointer"
            >
              <IconPlus class="w-3 h-3 opacity-75" />
              <span>Note</span>
            </button>
          </div>
        ) : (
          <>
            {/* Tags Inline Row */}
            <div class="flex flex-wrap items-center gap-1.5">
              {tags.map((tag) => (
                <span
                  key={tag}
                  data-testid="tag-chip"
                  class="inline-flex items-center gap-1 bg-zinc-100 dark:bg-white/[0.08] text-zinc-800 dark:text-zinc-200 text-[11.5px] font-medium pl-2 pr-1 py-0.5 rounded-md"
                >
                  <span>#{tag}</span>
                  <button
                    type="button"
                    onMouseDown={(e) => e.preventDefault()}
                    onClick={() => removeTag(tag)}
                    aria-label={`Remove tag ${tag}`}
                    class="w-3.5 h-3.5 rounded-xs inline-flex items-center justify-center text-zinc-400 hover:text-zinc-800 dark:hover:text-zinc-100 hover:bg-black/[0.06] dark:hover:bg-white/[0.1] transition-colors cursor-pointer"
                  >
                    <IconClose class="w-2.5 h-2.5" />
                  </button>
                </span>
              ))}

              {tagsOpen ? (
                <input
                  ref={tagInputRef}
                  id="rp-tag-input"
                  data-testid="tag-input"
                  aria-label="Add tag"
                  type="text"
                  value={tagInput}
                  onInput={(e) => setTagInput((e.target as HTMLInputElement).value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' || e.key === ',') {
                      e.preventDefault();
                      addTagFromInput(false);
                    } else if (e.key === 'Escape') {
                      e.preventDefault();
                      e.stopPropagation();
                      setTagInput('');
                      setTagsOpen(false);
                    } else if (e.key === 'Backspace' && tagInput === '' && tags.length > 0) {
                      const lastTag = tags[tags.length - 1];
                      if (lastTag !== undefined) removeTag(lastTag);
                    }
                  }}
                  onBlur={() => addTagFromInput(true)}
                  placeholder="Add tag, press Enter…"
                  class="h-7 min-w-[132px] flex-1 bg-transparent px-2 text-[12px] text-[#111113] dark:text-[#F4F4F5] placeholder:text-zinc-500 dark:placeholder:text-zinc-400 rounded-md border border-black/[0.1] dark:border-white/[0.12] focus:border-zinc-900/35 dark:focus:border-white/30 outline-none"
                />
              ) : tags.length > 0 ? (
                <button
                  type="button"
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => setTagsOpen(true)}
                  data-testid="expand-tags-btn"
                  aria-label="Add tag"
                  title="Add tag"
                  class="inline-flex items-center justify-center h-[22px] w-[22px] rounded-md border border-dashed border-zinc-300 dark:border-white/[0.16] text-zinc-500 hover:text-zinc-950 hover:border-zinc-400 hover:bg-zinc-100/70 dark:text-zinc-400 dark:hover:text-white dark:hover:bg-white/[0.08] transition-colors cursor-pointer"
                >
                  <IconPlus class="w-3 h-3" />
                </button>
              ) : (
                <button
                  type="button"
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => setTagsOpen(true)}
                  data-testid="expand-tags-btn"
                  class="inline-flex items-center gap-1 h-7 px-2.5 rounded-md text-[12px] font-medium text-zinc-600 dark:text-zinc-300 bg-zinc-100/80 hover:bg-zinc-200/75 dark:bg-white/[0.06] dark:hover:bg-white/[0.1] hover:text-zinc-950 dark:hover:text-white transition-colors cursor-pointer"
                >
                  <IconPlus class="w-3 h-3 opacity-75" />
                  <span>Tag</span>
                </button>
              )}
            </div>

            {/* Note Row (Always stable DOM slot: Expanded Textarea, Clickable Preview, or + Note Trigger) */}
            {noteOpen ? (
              <div class="space-y-1.5">
                <textarea
                  ref={noteTextareaRef}
                  id="rp-note-input"
                  data-testid="note-textarea"
                  aria-label="Note"
                  rows={2}
                  value={note}
                  onInput={(e) => setNote((e.target as HTMLTextAreaElement).value)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
                      e.preventDefault();
                      handleSaveNote();
                    } else if (e.key === 'Escape' && !noteDirty) {
                      e.preventDefault();
                      e.stopPropagation();
                      setNoteOpen(false);
                    }
                  }}
                  onBlur={() => {
                    if (noteDirty) {
                      handleSaveNote();
                    }
                  }}
                  placeholder="Add a note…"
                  class="block w-full resize-none rounded-lg bg-zinc-50/90 dark:bg-white/[0.04] px-2.5 py-2 text-[12.5px] leading-[1.45] text-[#111113] dark:text-[#F4F4F5] placeholder:text-zinc-500 dark:placeholder:text-zinc-400 border border-black/[0.09] dark:border-white/[0.11] focus:bg-white dark:focus:bg-white/[0.06] focus:border-zinc-900/30 dark:focus:border-white/30 outline-none transition-colors"
                />
                {noteDirty && (
                  <div class="flex items-center justify-end">
                    <button
                      type="button"
                      disabled={savingMeta}
                      onMouseDown={(e) => e.preventDefault()}
                      onClick={handleSaveNote}
                      data-testid="save-note-btn"
                      class="h-6 px-2.5 rounded-md bg-[#111113] hover:bg-zinc-800 dark:bg-[#F4F4F5] dark:hover:bg-white text-white dark:text-[#111113] text-[11.5px] font-medium transition-colors cursor-pointer disabled:opacity-50"
                    >
                      {savingMeta ? 'Saving…' : 'Save'}
                    </button>
                  </div>
                )}
              </div>
            ) : hasNote ? (
              <button
                type="button"
                onMouseDown={(e) => e.preventDefault()}
                onClick={() => {
                  if (tagsOpen) addTagFromInput(true);
                  setNoteOpen(true);
                }}
                data-testid="note-preview-btn"
                title="Edit note"
                class="w-full text-left text-[12.5px] leading-[1.45] text-zinc-600 dark:text-zinc-300 bg-zinc-50 hover:bg-zinc-100/85 dark:bg-white/[0.04] dark:hover:bg-white/[0.07] rounded-lg px-2.5 py-2 transition-colors cursor-pointer line-clamp-2"
              >
                {note}
              </button>
            ) : (
              <div>
                <button
                  type="button"
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => {
                    if (tagsOpen) addTagFromInput(true);
                    setNoteOpen(true);
                  }}
                  data-testid="expand-note-btn"
                  class="inline-flex items-center gap-1 h-7 px-2.5 rounded-md text-[12px] font-medium text-zinc-600 dark:text-zinc-300 bg-zinc-100/80 hover:bg-zinc-200/75 dark:bg-white/[0.06] dark:hover:bg-white/[0.1] hover:text-zinc-950 dark:hover:text-white transition-colors cursor-pointer"
                >
                  <IconPlus class="w-3 h-3 opacity-75" />
                  <span>Note</span>
                </button>
              </div>
            )}
          </>
        )}

        {(domError || toggleError) && (
          <div class="text-[11.5px] leading-snug text-red-600 dark:text-red-400">
            {domError ?? toggleError}
          </div>
        )}
      </section>

      {/* Zone 4a: Single-Line Highlighter Strip */}
      <div class="border-t border-black/[0.07] dark:border-white/[0.08] px-4 h-10 flex items-center justify-between gap-2">
        <div class="flex items-center gap-2 min-w-0">
          <IconHighlighter
            class={`w-3.5 h-3.5 shrink-0 transition-colors ${
              highlighterMode
                ? 'text-amber-600 dark:text-amber-400'
                : 'text-zinc-500 dark:text-zinc-400'
            }`}
          />
          <span class="text-[12.5px] font-medium text-[#111113] dark:text-[#F4F4F5]">
            Highlighter
          </span>
          <span class="text-[11px] text-zinc-500 dark:text-zinc-400">Alt+Shift+H</span>
        </div>

        <button
          type="button"
          role="switch"
          aria-checked={highlighterMode}
          aria-label="Highlighter"
          data-testid="highlighter-mode-toggle"
          onClick={handleToggleHighlighterMode}
          class={`relative inline-flex h-5 w-9 shrink-0 items-center rounded-full transition-colors duration-150 cursor-pointer ${
            highlighterMode ? 'bg-zinc-900 dark:bg-zinc-100' : 'bg-zinc-200 dark:bg-zinc-700'
          }`}
        >
          <span
            class={`inline-block h-4 w-4 transform rounded-full shadow-xs transition-transform duration-150 ${
              highlighterMode
                ? 'translate-x-[18px] bg-white dark:bg-[#161618]'
                : 'translate-x-[2px] bg-white'
            }`}
          />
        </button>
      </div>

      {/* Zone 4b: Compact Footer Actions */}
      <footer class="border-t border-black/[0.07] dark:border-white/[0.08] bg-zinc-50/70 dark:bg-white/[0.025] px-2 py-2 flex items-center justify-between gap-2">
        <div class="flex items-center gap-1 min-w-0">
          <button
            type="button"
            onClick={handleToggleArchive}
            data-testid="archive-toggle-btn"
            title={itemState === 'archive' ? 'Move back to Queue' : 'Archive item'}
            class={`inline-flex items-center gap-1.5 h-7 px-2 rounded-md text-[12px] font-medium transition-colors cursor-pointer whitespace-nowrap ${
              itemState === 'archive'
                ? 'bg-zinc-900 text-white dark:bg-zinc-100 dark:text-zinc-900'
                : 'text-zinc-600 hover:text-zinc-950 hover:bg-black/[0.05] dark:text-zinc-300 dark:hover:text-white dark:hover:bg-white/[0.07]'
            }`}
          >
            <IconArchive class="w-3.5 h-3.5 shrink-0" />
            <span>{itemState === 'archive' ? 'Archived' : 'Archive'}</span>
          </button>

          <button
            type="button"
            disabled={capturingDom}
            onClick={handleCaptureAuthorizedDom}
            data-testid="capture-dom-btn"
            title="Capture full page content privately (ideal for subscriber-only articles)"
            class="inline-flex items-center gap-1.5 h-7 px-2 rounded-md text-[12px] font-medium text-zinc-600 hover:text-zinc-950 hover:bg-black/[0.05] dark:text-zinc-300 dark:hover:text-white dark:hover:bg-white/[0.07] transition-colors cursor-pointer disabled:opacity-55 whitespace-nowrap"
          >
            {capturingDom ? (
              <>
                <span class="w-3 h-3 rounded-full border-[1.5px] border-zinc-400 border-t-zinc-800 dark:border-t-zinc-100 animate-spin shrink-0" />
                <span>Capturing…</span>
              </>
            ) : capturedBytes !== null ? (
              <>
                <IconCheck class="w-3.5 h-3.5 text-emerald-600 dark:text-emerald-400 shrink-0" />
                <span class="tabular-nums">Saved · {formatKb(capturedBytes)}</span>
              </>
            ) : (
              <>
                <IconPageCapture class="w-3.5 h-3.5 shrink-0" />
                <span>Save full page</span>
              </>
            )}
          </button>
        </div>

        {metaFeedback && (
          <span class="text-[11px] font-medium text-emerald-600 dark:text-emerald-400 shrink-0 pr-2">
            {metaFeedback}
          </span>
        )}
      </footer>
    </main>
  );
}
