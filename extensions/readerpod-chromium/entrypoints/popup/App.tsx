import { useEffect, useRef, useState } from 'preact/hooks';
import { browser } from '@wxt-dev/browser';
import { getWebAppOrigin, isStagingMode } from '../../lib/config';
import { sendMessage } from '../../lib/messaging';
import type { ExtensionHighlight, ItemState } from '../../lib/types';
import { checkUrlRestrictions, type UrlCheckResult } from '../../lib/url';
import {
  IconArchive,
  IconArrowLeft,
  IconCheck,
  IconClose,
  IconFullPage,
  IconHighlighter,
  IconNote,
  IconSettings,
  IconTag,
} from './icons';

declare const __READERPOD_TEST_MODE__: boolean | undefined;

interface ActiveTabInfo {
  id: number;
  url: string;
  title: string;
}

type SaveBannerKind =
  | 'saving'
  | 'saved_queue'
  | 'already_queue'
  | 'saved_private'
  | 'archived'
  | 'queued_offline'
  | 'error';

type SubView = 'main' | 'tags' | 'note' | 'settings';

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

function formatDisplayHost(hostname: string): string {
  return hostname.replace(/^www\./i, '');
}

export function App() {
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authenticated, setAuthenticated] = useState(false);
  const [userEmail, setUserEmail] = useState<string | null>(null);
  const [launchingSignIn, setLaunchingSignIn] = useState(false);
  const [authNotice, setAuthNotice] = useState<string | null>(null);

  const [tabInfo, setTabInfo] = useState<ActiveTabInfo | null>(null);
  const [urlCheck, setUrlCheck] = useState<UrlCheckResult | null>(null);

  const [bannerKind, setBannerKind] = useState<SaveBannerKind>('saving');
  const [bannerError, setBannerError] = useState<string | null>(null);
  const [libraryItemId, setLibraryItemId] = useState<string | null>(null);
  const [readerUrl, setReaderUrl] = useState<string | null>(null);
  const [itemState, setItemState] = useState<ItemState>('queue');
  const [visibilityZone, setVisibilityZone] = useState<'public' | 'private'>('public');

  const [tags, setTags] = useState<string[]>([]);
  const [tagInput, setTagInput] = useState('');

  const [note, setNote] = useState('');
  const [noteDraft, setNoteDraft] = useState('');

  const [savingMeta, setSavingMeta] = useState(false);
  const [metaError, setMetaError] = useState<string | null>(null);
  const [statusWhisper, setStatusWhisper] = useState<string | null>(null);

  const [capturingDom, setCapturingDom] = useState(false);
  const [domError, setDomError] = useState<string | null>(null);

  const [highlights, setHighlights] = useState<ExtensionHighlight[]>([]);
  const [highlighterMode, setHighlighterMode] = useState(false);
  const [autoRestore, setAutoRestore] = useState(false);
  const [highlighterError, setHighlighterError] = useState<string | null>(null);
  const [autoRestoreError, setAutoRestoreError] = useState<string | null>(null);

  const [subView, setSubView] = useState<SubView>('main');

  const autoSaveStartedRef = useRef(false);
  const tagInputRef = useRef<HTMLInputElement | null>(null);
  const noteTextareaRef = useRef<HTMLTextAreaElement | null>(null);
  const whisperTimerRef = useRef<number | null>(null);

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
      if (whisperTimerRef.current !== null) {
        window.clearTimeout(whisperTimerRef.current);
      }
    };
  }, []);

  // Auto-focus inputs when navigating into dedicated Tag or Note sub-views
  useEffect(() => {
    if (subView === 'tags') {
      tagInputRef.current?.focus();
    } else if (subView === 'note') {
      const el = noteTextareaRef.current;
      if (el) {
        el.focus();
        el.setSelectionRange(el.value.length, el.value.length);
      }
    }
  }, [subView]);

  // Escape cleanly returns from any sub-view back to main without dismissing the popup
  useEffect(() => {
    if (subView === 'main') return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        if (subView === 'tags') {
          setTagInput('');
          setMetaError(null);
        } else if (subView === 'note') {
          setNoteDraft(note);
          setMetaError(null);
        } else if (subView === 'settings') {
          setAutoRestoreError(null);
        }
        setSubView('main');
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [subView, note]);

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
        setAuthNotice('Your session expired. Sign in to continue.');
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
      setNoteDraft(res.note);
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

  const clearStatusWhisper = () => {
    if (whisperTimerRef.current !== null) {
      window.clearTimeout(whisperTimerRef.current);
      whisperTimerRef.current = null;
    }
    setStatusWhisper(null);
  };

  const showStatusWhisper = (message: string) => {
    clearStatusWhisper();
    setStatusWhisper(message);
    whisperTimerRef.current = window.setTimeout(() => {
      setStatusWhisper(null);
      whisperTimerRef.current = null;
    }, 2000);
  };

  const handleSignIn = async () => {
    setLaunchingSignIn(true);
    setAuthNotice(null);
    try {
      const res = await sendMessage('startOAuthSignIn');
      if (!res.ok) {
        setAuthNotice(res.error ?? 'Could not start sign-in.');
      }
    } catch {
      setAuthNotice('Could not reach ReaderPod. Please try again.');
    } finally {
      setLaunchingSignIn(false);
    }
  };

  const handleSignOut = async () => {
    await sendMessage('signOut');
    setAuthenticated(false);
    setUserEmail(null);
    setSubView('main');
    autoSaveStartedRef.current = false;
    setAuthNotice(null);
  };

  const persistMetadata = async (
    patch: {
      tags?: string[];
      note?: string;
      state?: 'queue' | 'archive';
    },
    whisperOnSuccess?: string,
  ): Promise<boolean> => {
    if (!tabInfo) return false;
    setSavingMeta(true);
    setMetaError(null);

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
      setSubView('main');
      setAuthNotice('Your session expired. Sign in again.');
      return false;
    }
    if (!res.ok) {
      setMetaError(res.error ?? 'Could not update item.');
      return false;
    }

    setMetaError(null);
    if (res.libraryItemId) {
      setLibraryItemId(res.libraryItemId);
    }
    if (res.tags !== undefined) {
      setTags(res.tags);
    }
    if (res.note !== undefined) {
      setNote(res.note);
      setNoteDraft(res.note);
    } else if (patch.note !== undefined) {
      setNote(patch.note);
      setNoteDraft(patch.note);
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

    if (res.queued) {
      showStatusWhisper('Queued offline');
    } else if (whisperOnSuccess) {
      showStatusWhisper(whisperOnSuccess);
    }
    return true;
  };

  const parseTagTokens = (raw: string): string[] =>
    raw
      .split(',')
      .map((t) => t.trim().replace(/^#+/, '').toLowerCase())
      .filter((t) => t.length > 0 && t.length <= 40);

  const addTagFromInput = async (
    whisperOnSuccess?: string,
  ): Promise<'saved' | 'noop' | 'failed'> => {
    const rawInput = tagInput;
    const cleaned = parseTagTokens(rawInput);
    setTagInput('');
    if (cleaned.length === 0) return 'noop';

    const previousTags = tags;
    const merged = Array.from(new Set([...previousTags, ...cleaned]));
    if (merged.length === previousTags.length) return 'noop';

    setTags(merged);
    const ok = await persistMetadata({ tags: merged, note }, whisperOnSuccess);
    if (!ok) {
      setTags(previousTags);
      setTagInput(rawInput);
      return 'failed';
    }
    return 'saved';
  };

  const handleTagsDone = async () => {
    if (savingMeta) return;
    const result = await addTagFromInput('Tags saved');
    if (result === 'failed') {
      return;
    }
    setMetaError(null);
    setSubView('main');
  };

  const removeTag = async (tagToRemove: string) => {
    const previousTags = tags;
    const next = previousTags.filter((t) => t !== tagToRemove);
    setTags(next);
    const ok = await persistMetadata({ tags: next, note });
    if (!ok) {
      setTags(previousTags);
    }
  };

  const handleToggleArchive = () => {
    const nextState: 'queue' | 'archive' = itemState === 'archive' ? 'queue' : 'archive';
    void persistMetadata(
      { tags, note, state: nextState },
      nextState === 'archive' ? 'Moved to Archive' : 'Moved to Queue',
    );
  };

  const openTagsSubView = () => {
    clearStatusWhisper();
    setMetaError(null);
    setTagInput('');
    setSubView('tags');
  };

  const openNoteSubView = () => {
    clearStatusWhisper();
    setMetaError(null);
    setNoteDraft(note);
    setSubView('note');
  };

  const openSettingsSubView = () => {
    clearStatusWhisper();
    setAutoRestoreError(null);
    setSubView('settings');
  };

  const handleSaveNote = async () => {
    const trimmed = noteDraft.trim();
    if (trimmed === note.trim() && noteDraft === note) {
      setMetaError(null);
      setSubView('main');
      return;
    }
    const ok = await persistMetadata(
      { tags, note: trimmed },
      trimmed.length > 0 ? 'Note saved' : 'Note cleared',
    );
    if (ok) {
      setSubView('main');
    }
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
      setSubView('main');
      setAuthNotice('Your session expired. Sign in again.');
      return;
    }
    if (!res.ok) {
      setDomError(res.error ?? 'Could not capture full page.');
      return;
    }

    setVisibilityZone('private');
    setBannerKind(res.queued ? 'queued_offline' : 'saved_private');
    if (res.libraryItemId) setLibraryItemId(res.libraryItemId);
    if (res.readerUrl) setReaderUrl(res.readerUrl);
    showStatusWhisper(res.queued ? 'Queued offline' : 'Full page saved');
  };

  const handleToggleHighlighterMode = async () => {
    if (!tabInfo) return;
    setHighlighterError(null);
    const next = !highlighterMode;
    const res = await sendMessage('setTabHighlighterMode', {
      tabId: tabInfo.id,
      enabled: next,
    });
    if (!res.ok) {
      setHighlighterError(res.error ?? 'Could not toggle Highlighter.');
      return;
    }
    setHighlighterMode(res.enabled);
    showStatusWhisper(res.enabled ? 'Highlighter on' : 'Highlighter off');
  };

  const handleToggleAutoRestore = async () => {
    setAutoRestoreError(null);
    const next = !autoRestore;

    if (next) {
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
        setAutoRestoreError(
          'Site permission declined. Highlights still restore whenever you open ReaderPod.',
        );
        return;
      }
    }

    const res = await sendMessage('setAutoRestoreEnabled', {
      enabled: next,
      tabId: tabInfo?.id,
    });
    if (!res.ok) {
      setAutoRestoreError(res.error ?? 'Could not update auto-restore.');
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
      <div class="px-6 py-12 flex items-center justify-center bg-white dark:bg-[#161618]">
        <span
          aria-label="Loading"
          class="w-5 h-5 rounded-full border-2 border-black/10 dark:border-white/15 border-t-[#111113] dark:border-t-[#F5F5F7] animate-spin"
        />
      </div>
    );
  }

  // --- Signed-Out View (Pure Centered Sculptural Canvas — ZERO protocol jargon) ---
  if (!authenticated) {
    return (
      <main
        class="px-6 py-7 flex flex-col items-center text-center bg-white dark:bg-[#161618]"
        data-testid="popup-signed-out"
      >
        {staging && (
          <span class="mb-3 inline-flex items-center rounded-full bg-black/[0.05] dark:bg-white/[0.09] px-2.5 py-0.5 text-[11px] font-medium text-zinc-500 dark:text-zinc-400">
            Staging
          </span>
        )}

        <img
          src="/icons/icon-128.png"
          alt="ReaderPod"
          class="h-14 w-14 select-none drop-shadow-[0_6px_14px_rgba(0,0,0,0.16)] dark:drop-shadow-[0_8px_18px_rgba(0,0,0,0.5)]"
        />

        <h1 class="mt-3.5 text-[18px] font-semibold tracking-[-0.02em] leading-[1.2] text-[#111113] dark:text-[#F5F5F7]">
          ReaderPod
        </h1>

        <p class="mt-1.5 max-w-[236px] text-[13px] leading-[1.45] text-zinc-500 dark:text-zinc-400 text-balance">
          Save articles and highlight anywhere on the web.
        </p>

        {authNotice && (
          <div
            role="alert"
            class="mt-4 w-full rounded-2xl bg-amber-500/[0.10] dark:bg-amber-400/[0.14] px-3.5 py-2.5 text-[12px] leading-[1.4] text-amber-800 dark:text-amber-200"
          >
            {authNotice}
          </div>
        )}

        <button
          type="button"
          disabled={launchingSignIn}
          onClick={handleSignIn}
          data-testid="oauth-signin-btn"
          class="mt-6 h-11 w-full rounded-full bg-[#111113] hover:bg-[#27272A] dark:bg-[#F5F5F7] dark:hover:bg-white text-white dark:text-[#111113] font-semibold text-[14px] tracking-[-0.01em] flex items-center justify-center transition active:scale-[0.985] cursor-pointer disabled:opacity-60"
        >
          {launchingSignIn ? 'Opening ReaderPod…' : 'Sign in with ReaderPod'}
        </button>
      </main>
    );
  }

  // --- Restricted URL View (Serene Centered Canvas — ZERO full-bleed borders) ---
  if (!urlCheck?.allowed) {
    return (
      <main
        class="px-6 pt-6 pb-5 flex flex-col items-center text-center bg-white dark:bg-[#161618]"
        data-testid="popup-restricted-url"
      >
        <img
          src="/icons/icon-128.png"
          alt="ReaderPod"
          class="h-14 w-14 select-none drop-shadow-[0_6px_14px_rgba(0,0,0,0.16)] dark:drop-shadow-[0_8px_18px_rgba(0,0,0,0.5)]"
        />

        <h1 class="mt-3.5 text-[17px] font-semibold tracking-[-0.02em] leading-[1.25] text-[#111113] dark:text-[#F5F5F7]">
          Can’t Save This Page
        </h1>

        <p class="mt-1.5 max-w-[264px] text-[13px] leading-[1.45] text-zinc-500 dark:text-zinc-400">
          {urlCheck?.message ?? 'Open an article or webpage to save or highlight it.'}
        </p>

        <button
          type="button"
          onClick={() => openUrlInNewTab(getWebAppOrigin())}
          class="mt-5 h-10 w-full rounded-full bg-black/[0.06] hover:bg-black/[0.10] dark:bg-white/[0.10] dark:hover:bg-white/[0.16] text-[#111113] dark:text-[#F5F5F7] font-semibold text-[13.5px] tracking-[-0.01em] flex items-center justify-center transition active:scale-[0.985] cursor-pointer"
        >
          Open ReaderPod
        </button>

        <div class="mt-4 flex items-center justify-center gap-2 text-[12px] text-zinc-400 dark:text-zinc-500 max-w-full">
          <span
            class="truncate max-w-[180px]"
            data-testid="connected-email"
            title={userEmail || 'Connected'}
          >
            {userEmail || 'Connected'}
          </span>
          <span aria-hidden="true">·</span>
          <button
            type="button"
            onClick={handleSignOut}
            data-testid="signout-btn"
            class="font-medium text-zinc-500 hover:text-red-600 dark:text-zinc-400 dark:hover:text-red-400 transition-colors cursor-pointer shrink-0"
          >
            Sign out
          </button>
        </div>
      </main>
    );
  }

  // --- Dedicated Tag Sub-View (Mirrors iOS ShareTagPickerSheet) ---
  if (subView === 'tags') {
    return (
      <main
        class="px-5 pt-4 pb-5 min-h-[208px] flex flex-col bg-white dark:bg-[#161618] rp-panel-enter"
        data-testid="popup-tags-view"
      >
        <header class="grid grid-cols-[1fr_auto_1fr] items-center">
          <button
            type="button"
            onClick={() => {
              setTagInput('');
              setMetaError(null);
              setSubView('main');
            }}
            data-testid="subview-back-btn"
            aria-label="Back"
            class="justify-self-start h-8 w-8 rounded-full bg-black/[0.05] hover:bg-black/[0.09] active:scale-95 dark:bg-white/[0.10] dark:hover:bg-white/[0.16] text-[#111113] dark:text-[#F5F5F7] inline-flex items-center justify-center transition cursor-pointer"
          >
            <IconArrowLeft class="w-4 h-4" />
          </button>

          <h1 class="text-[15px] font-semibold tracking-[-0.015em] text-[#111113] dark:text-[#F5F5F7]">
            Tags
          </h1>

          <button
            type="button"
            disabled={savingMeta}
            onClick={() => void handleTagsDone()}
            data-testid="tags-done-btn"
            class="justify-self-end h-8 px-3.5 rounded-full bg-[#111113] hover:bg-[#27272A] dark:bg-[#F5F5F7] dark:hover:bg-white text-white dark:text-[#111113] text-[13px] font-semibold transition active:scale-95 cursor-pointer disabled:opacity-55"
          >
            {savingMeta ? 'Saving…' : 'Done'}
          </button>
        </header>

        <input
          ref={tagInputRef}
          id="rp-tag-input"
          data-testid="tag-input"
          aria-label="Add a tag"
          type="text"
          value={tagInput}
          onInput={(e) => setTagInput((e.target as HTMLInputElement).value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' || e.key === ',') {
              e.preventDefault();
              void addTagFromInput();
            } else if (e.key === 'Backspace' && tagInput === '' && tags.length > 0) {
              const lastTag = tags[tags.length - 1];
              if (lastTag !== undefined) void removeTag(lastTag);
            }
          }}
          placeholder="Add a tag…"
          class="mt-4 h-10 w-full rounded-full bg-black/[0.05] dark:bg-white/[0.08] px-4 text-[13.5px] text-[#111113] dark:text-[#F5F5F7] placeholder:text-zinc-400 dark:placeholder:text-zinc-500 focus:outline-none focus:ring-2 focus:ring-black/15 dark:focus:ring-white/20 transition"
        />

        {metaError && (
          <div
            role="alert"
            data-testid="tags-error-alert"
            class="mt-3 w-full rounded-2xl bg-red-500/[0.08] dark:bg-red-500/[0.14] px-3 py-2 text-[12px] leading-[1.35] text-red-600 dark:text-red-300"
          >
            {metaError}
          </div>
        )}

        {tags.length > 0 ? (
          <div class="mt-4 flex flex-wrap gap-2 content-start flex-1">
            {tags.map((tag) => (
              <span
                key={tag}
                data-testid="tag-chip"
                class="inline-flex items-center gap-1.5 rounded-full bg-[#111113] text-white dark:bg-[#F5F5F7] dark:text-[#111113] pl-3 pr-2 py-1.5 text-[12.5px] font-medium leading-none"
              >
                <span>#{tag}</span>
                <button
                  type="button"
                  onClick={() => void removeTag(tag)}
                  aria-label={`Remove tag ${tag}`}
                  class="w-4 h-4 rounded-full inline-flex items-center justify-center text-white/70 hover:text-white hover:bg-white/15 dark:text-[#111113]/65 dark:hover:text-[#111113] dark:hover:bg-black/10 transition-colors cursor-pointer"
                >
                  <IconClose class="w-2.5 h-2.5" />
                </button>
              </span>
            ))}
          </div>
        ) : (
          <div class="flex-1 flex items-center justify-center py-8 px-4 text-center">
            <p class="text-[12.5px] leading-[1.45] text-zinc-400 dark:text-zinc-500 max-w-[230px]">
              Press Enter to add tags for organizing your library.
            </p>
          </div>
        )}
      </main>
    );
  }

  // --- Dedicated Note Sub-View (Mirrors iOS ShareNoteEditorSheet) ---
  if (subView === 'note') {
    const noteDirty = noteDraft.trim() !== note.trim();
    return (
      <main
        class="px-5 pt-4 pb-5 flex flex-col bg-white dark:bg-[#161618] rp-panel-enter"
        data-testid="popup-note-view"
      >
        <header class="grid grid-cols-[1fr_auto_1fr] items-center">
          <button
            type="button"
            onClick={() => {
              setNoteDraft(note);
              setMetaError(null);
              setSubView('main');
            }}
            data-testid="subview-back-btn"
            aria-label="Back"
            class="justify-self-start h-8 w-8 rounded-full bg-black/[0.05] hover:bg-black/[0.09] active:scale-95 dark:bg-white/[0.10] dark:hover:bg-white/[0.16] text-[#111113] dark:text-[#F5F5F7] inline-flex items-center justify-center transition cursor-pointer"
          >
            <IconArrowLeft class="w-4 h-4" />
          </button>

          <h1 class="text-[15px] font-semibold tracking-[-0.015em] text-[#111113] dark:text-[#F5F5F7]">
            Note
          </h1>

          <button
            type="button"
            disabled={!noteDirty || savingMeta}
            onClick={() => void handleSaveNote()}
            data-testid="save-note-btn"
            class={`justify-self-end h-8 px-3.5 rounded-full text-[13px] font-semibold transition ${
              noteDirty && !savingMeta
                ? 'bg-[#111113] hover:bg-[#27272A] dark:bg-[#F5F5F7] dark:hover:bg-white text-white dark:text-[#111113] active:scale-95 cursor-pointer'
                : 'bg-black/[0.06] dark:bg-white/[0.08] text-zinc-400 dark:text-zinc-500 cursor-default'
            }`}
          >
            {savingMeta ? 'Saving…' : 'Save'}
          </button>
        </header>

        <textarea
          ref={noteTextareaRef}
          id="rp-note-input"
          data-testid="note-textarea"
          aria-label="Note"
          value={noteDraft}
          onInput={(e) => setNoteDraft((e.target as HTMLTextAreaElement).value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
              e.preventDefault();
              if (noteDirty && !savingMeta) {
                void handleSaveNote();
              }
            }
          }}
          placeholder="Write a note about why you saved this…"
          class="mt-4 w-full rounded-2xl bg-black/[0.045] dark:bg-white/[0.07] p-3.5 text-[13.5px] leading-[1.5] text-[#111113] dark:text-[#F5F5F7] placeholder:text-zinc-400 dark:placeholder:text-zinc-500 min-h-[124px] resize-none focus:outline-none focus:ring-2 focus:ring-black/15 dark:focus:ring-white/20 transition"
        />

        {metaError && (
          <div
            role="alert"
            data-testid="note-error-alert"
            class="mt-3 w-full rounded-2xl bg-red-500/[0.08] dark:bg-red-500/[0.14] px-3 py-2 text-[12px] leading-[1.35] text-red-600 dark:text-red-300"
          >
            {metaError}
          </div>
        )}
      </main>
    );
  }

  // --- Inset-Grouped Preferences Sub-View (Native Apple HIG Settings) ---
  if (subView === 'settings') {
    const avatarInitial = (userEmail?.trim()[0] ?? 'R').toUpperCase();
    return (
      <main
        class="bg-[#F5F5F7] dark:bg-[#111113] px-4 pt-4 pb-5 flex flex-col rp-panel-enter"
        data-testid="popup-settings-view"
      >
        <header class="grid grid-cols-[1fr_auto_1fr] items-center">
          <button
            type="button"
            onClick={() => {
              setAutoRestoreError(null);
              setSubView('main');
            }}
            data-testid="popup-settings-back-btn"
            aria-label="Back"
            class="justify-self-start h-8 w-8 rounded-full bg-black/[0.06] hover:bg-black/[0.10] active:scale-95 dark:bg-white/[0.10] dark:hover:bg-white/[0.16] text-[#111113] dark:text-[#F5F5F7] inline-flex items-center justify-center transition cursor-pointer"
          >
            <IconArrowLeft class="w-4 h-4" />
          </button>

          <h1 class="text-[15px] font-semibold tracking-[-0.015em] text-[#111113] dark:text-[#F5F5F7]">
            Preferences
          </h1>

          <div class="justify-self-end w-8 flex justify-end">
            {staging && (
              <span class="inline-flex items-center rounded-full bg-black/[0.06] dark:bg-white/[0.10] px-2 py-0.5 text-[10.5px] font-medium text-zinc-500 dark:text-zinc-400">
                Staging
              </span>
            )}
          </div>
        </header>

        {/* Inset Group Card 1: Auto-restore highlights */}
        <section class="mt-4 rounded-2xl bg-white dark:bg-[#1C1C1E] p-3.5 shadow-[0_1px_2px_rgba(0,0,0,0.03)] dark:shadow-none">
          <div class="flex items-center justify-between gap-3">
            <div class="min-w-0">
              <div class="text-[13.5px] font-medium leading-[1.3] text-[#111113] dark:text-[#F5F5F7]">
                Auto-restore highlights
              </div>
              <p class="mt-0.5 text-[12px] leading-[1.35] text-zinc-500 dark:text-zinc-400">
                Automatically show highlights on revisited pages
              </p>
            </div>

            <button
              type="button"
              role="switch"
              aria-checked={autoRestore}
              aria-label="Auto-restore highlights"
              data-testid="auto-restore-toggle"
              onClick={handleToggleAutoRestore}
              class={`relative inline-flex h-[24px] w-[42px] shrink-0 items-center rounded-full p-[2px] transition-colors duration-200 cursor-pointer ${
                autoRestore
                  ? 'bg-[#34C759]'
                  : 'bg-black/[0.14] dark:bg-white/[0.18]'
              }`}
            >
              <span
                class={`inline-block h-[20px] w-[20px] rounded-full bg-white shadow-[0_1px_3px_rgba(0,0,0,0.22)] transition-transform duration-200 ${
                  autoRestore ? 'translate-x-[18px]' : 'translate-x-0'
                }`}
              />
            </button>
          </div>

          {autoRestoreError && (
            <p
              role="alert"
              data-testid="settings-error-alert"
              class="mt-2.5 text-[12px] leading-[1.4] text-amber-700 dark:text-amber-300"
            >
              {autoRestoreError}
            </p>
          )}
        </section>

        {/* Inset Group Card 2: Account */}
        <section class="mt-3 rounded-2xl bg-white dark:bg-[#1C1C1E] p-3.5 shadow-[0_1px_2px_rgba(0,0,0,0.03)] dark:shadow-none flex items-center justify-between gap-3">
          <div class="flex items-center gap-2.5 min-w-0">
            <span
              aria-hidden="true"
              class="h-[30px] w-[30px] rounded-full bg-[#111113] text-white dark:bg-[#F5F5F7] dark:text-[#111113] text-[12px] font-semibold inline-flex items-center justify-center shrink-0 select-none"
            >
              {avatarInitial}
            </span>
            <span
              class="text-[13px] font-medium text-[#111113] dark:text-[#F5F5F7] truncate"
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
            class="text-[12.5px] font-medium text-red-600 dark:text-red-400 hover:opacity-75 transition-opacity cursor-pointer shrink-0"
          >
            Sign out
          </button>
        </section>
      </main>
    );
  }

  // --- Main Saved View (Mirrors Native iOS InstantShareSheetView) ---
  const statusHeadline = (() => {
    switch (bannerKind) {
      case 'saving':
        return (
          <span class="inline-flex items-center gap-2">
            <span class="w-3.5 h-3.5 rounded-full border-[1.75px] border-black/15 dark:border-white/20 border-t-[#111113] dark:border-t-[#F5F5F7] animate-spin shrink-0" />
            <span>Saving to ReaderPod…</span>
          </span>
        );
      case 'saved_queue':
        return 'Saved to ReaderPod';
      case 'already_queue':
        return 'Already in ReaderPod';
      case 'saved_private':
        return 'Saved Privately';
      case 'archived':
        return 'Archived';
      case 'queued_offline':
        return 'Queued Offline';
      case 'error':
        return <span class="text-red-600 dark:text-red-400">Couldn’t Save Page</span>;
    }
  })();

  const hasNote = note.trim().length > 0;
  const isSavingInitial = bannerKind === 'saving';
  const displayHost = formatDisplayHost(urlCheck.hostname);
  const inlineError = bannerError ?? metaError ?? domError ?? highlighterError;

  const circleInactive =
    'bg-black/[0.055] text-[#111113] hover:bg-black/[0.10] dark:bg-white/[0.10] dark:text-[#F5F5F7] dark:hover:bg-white/[0.16]';
  const circleActive =
    'bg-[#111113] text-white hover:bg-[#27272A] dark:bg-[#F5F5F7] dark:text-[#111113] dark:hover:bg-white';
  const circleHighlightActive =
    'bg-[#F5C518] text-[#111113] hover:bg-[#EAB308] dark:bg-[#FACC15] dark:text-[#111113] dark:hover:bg-[#FDE047]';

  return (
    <main
      class="relative px-5 pt-6 pb-5 flex flex-col bg-white dark:bg-[#161618]"
      data-testid="popup-saved"
    >
      {/* Floating Corner Controls (ZERO divider border, zero forehead waste) */}
      {staging && (
        <span class="absolute top-4 left-4 inline-flex items-center rounded-full bg-black/[0.05] dark:bg-white/[0.09] px-2.5 py-0.5 text-[11px] font-medium text-zinc-500 dark:text-zinc-400">
          Staging
        </span>
      )}

      <button
        type="button"
        onClick={openSettingsSubView}
        data-testid="popup-settings-btn"
        aria-label="Preferences"
        title="Preferences"
        class="absolute top-3.5 right-3.5 h-8 w-8 rounded-full bg-black/[0.05] hover:bg-black/[0.09] active:scale-95 dark:bg-white/[0.09] dark:hover:bg-white/[0.15] text-zinc-600 hover:text-[#111113] dark:text-zinc-300 dark:hover:text-white inline-flex items-center justify-center transition cursor-pointer"
      >
        <IconSettings class="w-[15px] h-[15px]" />
      </button>

      {/* Centered Hero Block */}
      <section class="flex flex-col items-center text-center">
        <img
          src="/icons/icon-128.png"
          alt="ReaderPod"
          class="h-14 w-14 select-none drop-shadow-[0_6px_14px_rgba(0,0,0,0.16)] dark:drop-shadow-[0_8px_18px_rgba(0,0,0,0.5)]"
        />

        <h1
          data-testid="save-status-banner"
          class="mt-3.5 text-[17px] font-semibold leading-[1.25] tracking-[-0.02em] text-[#111113] dark:text-[#F5F5F7]"
        >
          {statusHeadline}
        </h1>

        {statusWhisper && (
          <p
            data-testid="status-whisper"
            class="mt-1 text-[12px] font-medium text-emerald-600 dark:text-emerald-400 rp-fade-in"
          >
            {statusWhisper}
          </p>
        )}

        <div class="mt-1.5 max-w-[288px]">
          <p class="text-[13px] leading-[1.35] text-zinc-600 dark:text-zinc-300 line-clamp-2 break-words text-balance">
            {tabInfo?.title || displayHost}
          </p>

          <div class="mt-1 flex items-center justify-center gap-1.5 text-[12px] text-zinc-400 dark:text-zinc-500">
            <span class="truncate max-w-[180px]">{displayHost}</span>
            {highlights.length > 0 && (
              <>
                <span aria-hidden="true">·</span>
                <span
                  data-testid="highlight-count-pill"
                  class="inline-flex items-center gap-1 font-medium text-amber-600 dark:text-amber-400 tabular-nums shrink-0"
                >
                  <span class="w-1.5 h-1.5 rounded-full bg-amber-400 dark:bg-amber-300 shrink-0" />
                  <span>
                    {highlights.length} {highlights.length === 1 ? 'highlight' : 'highlights'}
                  </span>
                </span>
              </>
            )}
          </div>
        </div>

        {/* Populated Metadata Preview (ZERO clutter when empty) */}
        {(tags.length > 0 || hasNote) && (
          <div class="mt-3 flex flex-col items-center w-full">
            {tags.length > 0 && (
              <div class="flex flex-wrap justify-center gap-1.5 max-w-[296px]">
                {tags.map((tag) => (
                  <span
                    key={tag}
                    data-testid="tag-chip"
                    class="inline-flex items-center gap-1 rounded-full bg-black/[0.055] dark:bg-white/[0.10] pl-2.5 pr-1.5 py-1 text-[11.5px] font-medium text-[#111113] dark:text-[#F5F5F7] leading-none"
                  >
                    <span>#{tag}</span>
                    <button
                      type="button"
                      onClick={() => void removeTag(tag)}
                      aria-label={`Remove tag ${tag}`}
                      class="w-4 h-4 -mr-0.5 rounded-full inline-flex items-center justify-center text-zinc-400 hover:text-[#111113] hover:bg-black/[0.08] dark:text-zinc-400 dark:hover:text-white dark:hover:bg-white/[0.14] transition-colors cursor-pointer"
                    >
                      <IconClose class="w-2.5 h-2.5" />
                    </button>
                  </span>
                ))}
              </div>
            )}

            {hasNote && (
              <button
                type="button"
                onClick={openNoteSubView}
                data-testid="note-preview-btn"
                aria-label="Edit note"
                class={`max-w-[276px] line-clamp-2 text-center text-[12px] leading-[1.4] italic text-zinc-500 dark:text-zinc-400 hover:text-zinc-800 dark:hover:text-zinc-200 transition-colors cursor-pointer text-balance ${
                  tags.length > 0 ? 'mt-2' : ''
                }`}
              >
                “{note.trim()}”
              </button>
            )}
          </div>
        )}

        {inlineError && (
          <div
            role="alert"
            class="mt-3 w-full rounded-2xl bg-red-500/[0.08] dark:bg-red-500/[0.14] px-3 py-2 text-[12px] leading-[1.35] text-red-600 dark:text-red-300"
          >
            {inlineError}
          </div>
        )}
      </section>

      {/* Primary Full-Width Pill CTA */}
      <a
        href={readerUrl ?? getWebAppOrigin()}
        onClick={(e) => {
          e.preventDefault();
          if (isSavingInitial) return;
          openUrlInNewTab(readerUrl ?? getWebAppOrigin());
        }}
        data-testid="open-in-readerpod-link"
        aria-disabled={isSavingInitial}
        class={`mt-5 h-11 w-full rounded-full bg-[#111113] text-white hover:bg-[#27272A] dark:bg-[#F5F5F7] dark:text-[#111113] dark:hover:bg-white font-semibold text-[14px] tracking-[-0.01em] flex items-center justify-center transition active:scale-[0.985] ${
          isSavingInitial ? 'opacity-50 pointer-events-none' : 'cursor-pointer'
        }`}
      >
        Read Now
      </a>

      {/* 5 Symmetrical Circular Quick-Action Buttons (Mirrors iOS InstantShareSheetView) */}
      <div
        class={`mt-5 grid grid-cols-5 gap-1 ${
          isSavingInitial ? 'opacity-45 pointer-events-none' : ''
        }`}
      >
        {/* 1. Tag */}
        <div class="flex flex-col items-center gap-1.5">
          <button
            type="button"
            onClick={openTagsSubView}
            data-testid="expand-tags-btn"
            aria-label="Tag"
            aria-pressed={tags.length > 0}
            class={`h-11 w-11 rounded-full flex items-center justify-center transition-all duration-150 active:scale-95 cursor-pointer ${
              tags.length > 0 ? circleActive : circleInactive
            }`}
          >
            <IconTag class="w-[18px] h-[18px]" filled={tags.length > 0} />
          </button>
          <span class="text-[11px] font-medium text-zinc-500 dark:text-zinc-400 whitespace-nowrap">
            Tag
          </span>
        </div>

        {/* 2. Note */}
        <div class="flex flex-col items-center gap-1.5">
          <button
            type="button"
            onClick={openNoteSubView}
            data-testid="expand-note-btn"
            aria-label="Note"
            aria-pressed={hasNote}
            class={`h-11 w-11 rounded-full flex items-center justify-center transition-all duration-150 active:scale-95 cursor-pointer ${
              hasNote ? circleActive : circleInactive
            }`}
          >
            <IconNote class="w-[18px] h-[18px]" filled={hasNote} />
          </button>
          <span class="text-[11px] font-medium text-zinc-500 dark:text-zinc-400 whitespace-nowrap">
            Note
          </span>
        </div>

        {/* 3. Highlight */}
        <div class="flex flex-col items-center gap-1.5">
          <button
            type="button"
            role="switch"
            aria-checked={highlighterMode}
            aria-label="Highlight"
            data-testid="highlighter-mode-toggle"
            onClick={handleToggleHighlighterMode}
            class={`h-11 w-11 rounded-full flex items-center justify-center transition-all duration-150 active:scale-95 cursor-pointer ${
              highlighterMode ? circleHighlightActive : circleInactive
            }`}
          >
            <IconHighlighter class="w-[18px] h-[18px]" filled={highlighterMode} />
          </button>
          <span class="text-[11px] font-medium text-zinc-500 dark:text-zinc-400 whitespace-nowrap">
            Highlight
          </span>
        </div>

        {/* 4. Full Page */}
        <div class="flex flex-col items-center gap-1.5">
          <button
            type="button"
            disabled={capturingDom}
            onClick={handleCaptureAuthorizedDom}
            data-testid="capture-dom-btn"
            aria-label="Full Page"
            aria-pressed={visibilityZone === 'private'}
            class={`h-11 w-11 rounded-full flex items-center justify-center transition-all duration-150 active:scale-95 cursor-pointer disabled:opacity-60 ${
              visibilityZone === 'private' ? circleActive : circleInactive
            }`}
          >
            {capturingDom ? (
              <span class="w-4 h-4 rounded-full border-[1.75px] border-current/25 border-t-current animate-spin" />
            ) : visibilityZone === 'private' ? (
              <IconCheck class="w-[18px] h-[18px]" />
            ) : (
              <IconFullPage class="w-[18px] h-[18px]" />
            )}
          </button>
          <span class="text-[11px] font-medium text-zinc-500 dark:text-zinc-400 whitespace-nowrap">
            Full Page
          </span>
        </div>

        {/* 5. Archive */}
        <div class="flex flex-col items-center gap-1.5">
          <button
            type="button"
            onClick={handleToggleArchive}
            data-testid="archive-toggle-btn"
            aria-label={itemState === 'archive' ? 'Archived' : 'Archive'}
            aria-pressed={itemState === 'archive'}
            class={`h-11 w-11 rounded-full flex items-center justify-center transition-all duration-150 active:scale-95 cursor-pointer ${
              itemState === 'archive' ? circleActive : circleInactive
            }`}
          >
            <IconArchive class="w-[18px] h-[18px]" filled={itemState === 'archive'} />
          </button>
          <span class="text-[11px] font-medium text-zinc-500 dark:text-zinc-400 whitespace-nowrap">
            Archive
          </span>
        </div>
      </div>
    </main>
  );
}
