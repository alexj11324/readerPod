import { useEffect, useRef, useState } from 'preact/hooks';
import { browser } from '@wxt-dev/browser';
import { getWebAppOrigin, isStagingMode } from '../../lib/config';
import { sendMessage } from '../../lib/messaging';
import type { ExtensionHighlight, ItemState } from '../../lib/types';
import { checkUrlRestrictions, type UrlCheckResult } from '../../lib/url';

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

  const [bannerKind, setBannerKind] = useState<SaveBannerKind>('saving');
  const [bannerError, setBannerError] = useState<string | null>(null);
  const [libraryItemId, setLibraryItemId] = useState<string | null>(null);
  const [readerUrl, setReaderUrl] = useState<string | null>(null);
  const [itemState, setItemState] = useState<ItemState>('queue');
  const [visibilityZone, setVisibilityZone] = useState<'public' | 'private'>('public');

  const [tags, setTags] = useState<string[]>([]);
  const [tagInput, setTagInput] = useState('');
  const [note, setNote] = useState('');
  const [savedNoteRef, setSavedNoteRef] = useState('');
  const [savingMeta, setSavingMeta] = useState(false);
  const [metaFeedback, setMetaFeedback] = useState<string | null>(null);

  const [capturingDom, setCapturingDom] = useState(false);
  const [capturedBytes, setCapturedBytes] = useState<number | null>(null);
  const [domError, setDomError] = useState<string | null>(null);

  const [highlights, setHighlights] = useState<ExtensionHighlight[]>([]);
  const [highlighterMode, setHighlighterMode] = useState(false);
  const [autoRestore, setAutoRestore] = useState(false);
  const [toggleError, setToggleError] = useState<string | null>(null);

  const autoSaveStartedRef = useRef(false);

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
  }, []);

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
      setAuthNotice('Your session expired. Sign in again.');
      return;
    }
    if (!res.ok) {
      setMetaFeedback(res.error ?? 'Update failed');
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
    setMetaFeedback(res.queued ? 'Queued offline' : 'Saved');
    setTimeout(() => setMetaFeedback(null), 1800);
  };

  const addTagFromInput = () => {
    const cleaned = tagInput
      .split(',')
      .map((t) => t.trim().toLowerCase())
      .filter((t) => t.length > 0 && t.length <= 40);

    if (cleaned.length === 0) {
      setTagInput('');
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
      setToggleError(res.error ?? 'Could not toggle Highlighter Mode.');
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
        setToggleError('Permission declined. Highlights can still be restored when you open ReaderPod.');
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

  if (loadingAuth) {
    return (
      <div class="p-5 flex items-center justify-center min-h-[210px]">
        <div class="flex items-center gap-2.5 text-[13px] text-zinc-500 dark:text-zinc-400">
          <span class="w-4 h-4 rounded-full border-2 border-zinc-300 dark:border-zinc-700 border-t-zinc-900 dark:border-t-zinc-100 animate-spin" />
          <span>Connecting to ReaderPod…</span>
        </div>
      </div>
    );
  }

  // --- Signed-Out View (Pure OAuth 2.0 + PKCE — ZERO manual token input!) ---
  if (!authenticated) {
    const webHost = new URL(getWebAppOrigin()).host;
    const staging = isStagingMode();
    return (
      <main
        class="p-5 flex flex-col gap-4"
        data-testid="popup-signed-out"
      >
        <div class="flex items-center gap-3">
          <img
            src="/icons/icon-48.png"
            alt="ReaderPod"
            class="w-10 h-10 rounded-[10px] shadow-xs ring-1 ring-black/10 dark:ring-white/12"
          />
          <div class="min-w-0">
            <div class="flex items-center gap-2">
              <h1 class="text-[16px] font-semibold tracking-tight text-zinc-900 dark:text-zinc-50 leading-tight">
                ReaderPod
              </h1>
              {staging && (
                <span class="px-1.5 py-0.5 rounded-md text-[10px] font-semibold uppercase tracking-wide bg-amber-500/15 text-amber-800 dark:text-amber-300 ring-1 ring-amber-500/30">
                  Staging
                </span>
              )}
            </div>
            <p class="text-[12px] text-zinc-500 dark:text-zinc-400 mt-0.5">
              Save from your browser &amp; highlight the open web
            </p>
          </div>
        </div>

        <div class="rounded-2xl bg-white dark:bg-[#1C1C1E] p-4 ring-1 ring-black/[0.08] dark:ring-white/[0.12] space-y-3">
          <p class="text-[13px] leading-relaxed text-zinc-600 dark:text-zinc-300">
            Save articles in one click, capture subscriber-only pages privately, and highlight the open web with zero page clutter.
          </p>

          {authNotice && (
            <div
              role="alert"
              class="rounded-lg bg-amber-50 dark:bg-amber-950/40 px-3 py-2 text-[12px] text-amber-800 dark:text-amber-200 ring-1 ring-amber-500/20"
            >
              {authNotice}
            </div>
          )}

          <button
            type="button"
            disabled={launchingSignIn}
            onClick={handleSignIn}
            data-testid="oauth-signin-btn"
            class="w-full py-2.5 px-4 rounded-xl bg-zinc-900 hover:bg-zinc-800 active:scale-[0.99] dark:bg-zinc-100 dark:hover:bg-white text-white dark:text-zinc-900 font-medium text-[13px] transition cursor-pointer disabled:opacity-60 flex items-center justify-center gap-2"
          >
            <span>{launchingSignIn ? 'Opening ReaderPod…' : 'Sign in with ReaderPod'}</span>
            <span aria-hidden="true">→</span>
          </button>

          <p class="text-[11px] text-center text-zinc-400 dark:text-zinc-500">
            OAuth 2.0 + PKCE via {webHost}
          </p>
        </div>
      </main>
    );
  }

  // --- Restricted URL View ---
  if (!urlCheck?.allowed) {
    return (
      <main class="p-4 flex flex-col gap-3" data-testid="popup-restricted-url">
        <header class="flex items-center justify-between">
          <div class="flex items-center gap-2">
            <img
              src="/icons/icon-32.png"
              alt="ReaderPod"
              class="w-6 h-6 rounded-md ring-1 ring-black/10 dark:ring-white/10"
            />
            <span class="text-[14px] font-semibold tracking-tight">ReaderPod</span>
          </div>
          <button
            type="button"
            onClick={() => openUrlInNewTab(getWebAppOrigin())}
            class="text-[12px] font-medium text-[#0052AD] dark:text-[#6BB8FF] hover:underline cursor-pointer"
          >
            Open Web App ↗
          </button>
        </header>

        <section class="rounded-2xl bg-white dark:bg-[#1C1C1E] p-4 ring-1 ring-black/[0.08] dark:ring-white/[0.12] space-y-1.5">
          <div class="text-[13px] font-medium text-zinc-900 dark:text-zinc-100">
            This page cannot be clipped
          </div>
          <p class="text-[12px] leading-relaxed text-zinc-500 dark:text-zinc-400">
            {urlCheck?.message ?? 'Open an http:// or https:// webpage to save or highlight it.'}
          </p>
        </section>

        <footer class="flex items-center justify-between pt-1 px-1 text-[11px] text-zinc-500 dark:text-zinc-400">
          <span class="truncate max-w-[230px]">{userEmail || 'Connected'}</span>
          <button
            type="button"
            onClick={handleSignOut}
            data-testid="signout-btn"
            class="text-zinc-500 hover:text-zinc-900 dark:hover:text-zinc-100 font-medium cursor-pointer"
          >
            Sign out
          </button>
        </footer>
      </main>
    );
  }

  // --- Signed-In Valid Webpage Popup ---
  const bannerMeta = (() => {
    switch (bannerKind) {
      case 'saving':
        return {
          label: 'Saving to Queue…',
          dotClass: 'bg-zinc-400 animate-pulse',
          bgClass: 'bg-zinc-100 dark:bg-zinc-800/80 text-zinc-700 dark:text-zinc-200',
        };
      case 'saved_queue':
        return {
          label: 'Saved to Queue',
          dotClass: 'bg-emerald-500',
          bgClass: 'bg-emerald-500/10 text-emerald-800 dark:text-emerald-300',
        };
      case 'already_queue':
        return {
          label: 'Already in Queue',
          dotClass: 'bg-sky-500',
          bgClass: 'bg-sky-500/10 text-sky-800 dark:text-sky-300',
        };
      case 'saved_private':
        return {
          label: 'Saved privately',
          dotClass: 'bg-amber-500',
          bgClass: 'bg-amber-500/12 text-amber-900 dark:text-amber-300',
        };
      case 'archived':
        return {
          label: 'Archived',
          dotClass: 'bg-zinc-500',
          bgClass: 'bg-zinc-200/80 dark:bg-zinc-800 text-zinc-700 dark:text-zinc-300',
        };
      case 'queued_offline':
        return {
          label: 'Queued offline',
          dotClass: 'bg-amber-500',
          bgClass: 'bg-amber-500/10 text-amber-800 dark:text-amber-300',
        };
      case 'error':
        return {
          label: 'Save failed',
          dotClass: 'bg-red-500',
          bgClass: 'bg-red-500/10 text-red-700 dark:text-red-300',
        };
    }
  })();

  return (
    <main class="p-3.5 flex flex-col gap-3" data-testid="popup-saved">
      {/* Status Banner */}
      <section class="rounded-2xl bg-white dark:bg-[#1C1C1E] p-3.5 ring-1 ring-black/[0.08] dark:ring-white/[0.12] space-y-2.5">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span
            data-testid="save-status-banner"
            class={`inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full text-[12px] font-medium whitespace-nowrap shrink-0 ${bannerMeta.bgClass}`}
          >
            <span class={`w-2 h-2 shrink-0 rounded-full ${bannerMeta.dotClass}`} />
            <span>{bannerMeta.label}</span>
          </span>

          <div class="flex items-center gap-1.5 shrink-0">
            {isStagingMode() && (
              <span class="px-1.5 py-0.5 rounded-md text-[10px] font-semibold uppercase tracking-wide bg-amber-500/15 text-amber-800 dark:text-amber-300">
                Staging
              </span>
            )}
            {highlights.length > 0 && (
              <span
                data-testid="highlight-count-pill"
                class="inline-flex items-center gap-1 px-2 py-0.5 rounded-full text-[11px] font-medium bg-yellow-200/80 dark:bg-yellow-500/20 text-yellow-950 dark:text-yellow-200 tabular-nums"
              >
                <span class="w-2 h-2 rounded-xs bg-yellow-400" />
                {highlights.length}
              </span>
            )}
            {readerUrl && (
              <a
                href={readerUrl}
                onClick={(e) => {
                  e.preventDefault();
                  openUrlInNewTab(readerUrl);
                }}
                data-testid="open-in-readerpod-link"
                class="text-[12px] font-medium text-[#0052AD] dark:text-[#6BB8FF] hover:underline whitespace-nowrap"
              >
                Open in ReaderPod ↗
              </a>
            )}
          </div>
        </div>

        <div class="min-w-0">
          <div class="text-[13px] font-semibold text-zinc-900 dark:text-zinc-50 truncate">
            {tabInfo?.title || urlCheck.hostname}
          </div>
          <div class="text-[11px] text-zinc-500 dark:text-zinc-400 truncate mt-0.5">
            {urlCheck.hostname}
            {capturedBytes !== null && ` · ${formatKb(capturedBytes)} private snapshot`}
          </div>
        </div>

        {bannerError && (
          <div class="text-[12px] text-red-600 dark:text-red-400 bg-red-50 dark:bg-red-950/40 rounded-lg px-2.5 py-1.5">
            {bannerError}
          </div>
        )}
      </section>

      {/* Tags & Note Editor */}
      <section class="rounded-2xl bg-white dark:bg-[#1C1C1E] p-3.5 ring-1 ring-black/[0.08] dark:ring-white/[0.12] space-y-3">
        {/* Tags */}
        <div class="space-y-1.5">
          <div class="flex items-center justify-between">
            <label
              for="rp-tag-input"
              class="text-[11px] font-semibold uppercase tracking-wider text-zinc-500 dark:text-zinc-400"
            >
              Tags
            </label>
            {metaFeedback && (
              <span class="text-[11px] text-emerald-600 dark:text-emerald-400 font-medium">
                {metaFeedback}
              </span>
            )}
          </div>
          <div class="flex flex-wrap items-center gap-1.5 rounded-xl bg-[#F4F4F6] dark:bg-[#27272A] px-2.5 py-1.5 ring-1 ring-black/[0.05] dark:ring-white/[0.08] focus-within:ring-2 focus-within:ring-zinc-900/20 dark:focus-within:ring-white/25">
            {tags.map((tag) => (
              <span
                key={tag}
                data-testid="tag-chip"
                class="inline-flex items-center gap-1 px-2 py-0.5 rounded-md bg-white dark:bg-[#1C1C1E] text-[12px] font-medium text-zinc-800 dark:text-zinc-200 shadow-2xs ring-1 ring-black/[0.06] dark:ring-white/[0.08]"
              >
                <span>#{tag}</span>
                <button
                  type="button"
                  onClick={() => removeTag(tag)}
                  aria-label={`Remove tag ${tag}`}
                  class="text-zinc-400 hover:text-zinc-700 dark:hover:text-zinc-100 cursor-pointer leading-none"
                >
                  ×
                </button>
              </span>
            ))}
            <input
              id="rp-tag-input"
              data-testid="tag-input"
              type="text"
              value={tagInput}
              onInput={(e) => setTagInput((e.target as HTMLInputElement).value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter' || e.key === ',') {
                  e.preventDefault();
                  addTagFromInput();
                } else if (e.key === 'Backspace' && tagInput === '' && tags.length > 0) {
                  const lastTag = tags[tags.length - 1];
                  if (lastTag !== undefined) removeTag(lastTag);
                }
              }}
              onBlur={addTagFromInput}
              placeholder={tags.length === 0 ? 'Add tags (press Enter)…' : 'Add tag…'}
              class="flex-1 min-w-[90px] bg-transparent text-[12px] text-zinc-900 dark:text-zinc-100 placeholder:text-zinc-400 outline-none py-0.5"
            />
          </div>
        </div>

        {/* Save Note */}
        <div class="space-y-1.5">
          <label
            for="rp-note-input"
            class="text-[11px] font-semibold uppercase tracking-wider text-zinc-500 dark:text-zinc-400 block"
          >
            Note
          </label>
          <textarea
            id="rp-note-input"
            data-testid="note-textarea"
            rows={2}
            value={note}
            onInput={(e) => setNote((e.target as HTMLTextAreaElement).value)}
            onBlur={handleSaveNote}
            placeholder="Why are you saving this?"
            class="w-full resize-none rounded-xl bg-[#F4F4F6] dark:bg-[#27272A] px-2.5 py-2 text-[12px] leading-relaxed text-zinc-900 dark:text-zinc-100 placeholder:text-zinc-400 ring-1 ring-black/[0.05] dark:ring-white/[0.08] focus:ring-2 focus:ring-zinc-900/20 dark:focus:ring-white/25 outline-none"
          />
          {note !== savedNoteRef && (
            <div class="flex justify-end">
              <button
                type="button"
                disabled={savingMeta}
                onMouseDown={(e) => e.preventDefault()}
                onClick={handleSaveNote}
                data-testid="save-note-btn"
                class="px-2.5 py-1 rounded-lg bg-zinc-900 dark:bg-zinc-100 text-white dark:text-zinc-900 text-[11px] font-medium cursor-pointer disabled:opacity-50"
              >
                {savingMeta ? 'Saving…' : 'Save note'}
              </button>
            </div>
          )}
        </div>

        {/* Primary Actions: Archive & Authorized DOM Capture */}
        <div class="grid grid-cols-2 gap-2 pt-0.5">
          <button
            type="button"
            onClick={handleToggleArchive}
            data-testid="archive-toggle-btn"
            class={`px-3 py-2 rounded-xl text-[12px] font-medium transition cursor-pointer ring-1 ${
              itemState === 'archive'
                ? 'bg-zinc-900 text-white ring-zinc-900 dark:bg-zinc-100 dark:text-zinc-900 dark:ring-zinc-100'
                : 'bg-[#F4F4F6] hover:bg-zinc-200/80 dark:bg-[#27272A] dark:hover:bg-zinc-700/70 text-zinc-800 dark:text-zinc-200 ring-black/[0.06] dark:ring-white/[0.08]'
            }`}
          >
            {itemState === 'archive' ? 'Archived ✓' : 'Archive'}
          </button>

          <button
            type="button"
            disabled={capturingDom}
            onClick={handleCaptureAuthorizedDom}
            data-testid="capture-dom-btn"
            class="px-3 py-2 rounded-xl text-[12px] font-medium bg-[#F4F4F6] hover:bg-zinc-200/80 dark:bg-[#27272A] dark:hover:bg-zinc-700/70 text-zinc-900 dark:text-zinc-100 ring-1 ring-black/[0.06] dark:ring-white/[0.08] transition cursor-pointer disabled:opacity-60 truncate"
          >
            {capturingDom ? 'Capturing…' : 'Save page content'}
          </button>
        </div>

        {domError && (
          <div class="text-[11px] text-red-600 dark:text-red-400">
            {domError}
          </div>
        )}
      </section>

      {/* Highlighting Controls */}
      <section class="rounded-2xl bg-white dark:bg-[#1C1C1E] p-3.5 ring-1 ring-black/[0.08] dark:ring-white/[0.12] space-y-2.5">
        <div class="flex items-center justify-between gap-3">
          <div class="min-w-0">
            <div class="text-[12px] font-medium text-zinc-900 dark:text-zinc-100">
              Highlighter Mode
            </div>
            <div class="text-[11px] text-zinc-500 dark:text-zinc-400 leading-snug">
              Show highlight pill on selection (or use Right-Click / Alt+Shift+H)
            </div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={highlighterMode}
            data-testid="highlighter-mode-toggle"
            onClick={handleToggleHighlighterMode}
            class={`relative inline-flex h-5 w-9 shrink-0 rounded-full transition-colors cursor-pointer ${
              highlighterMode ? 'bg-yellow-500' : 'bg-zinc-300 dark:bg-zinc-700'
            }`}
          >
            <span
              class={`inline-block h-4 w-4 transform rounded-full bg-white shadow-xs transition-transform mt-0.5 ${
                highlighterMode ? 'translate-x-4.5' : 'translate-x-0.5'
              }`}
            />
          </button>
        </div>

        <div class="h-px bg-black/[0.06] dark:bg-white/[0.08]" />

        <div class="flex items-center justify-between gap-3">
          <div class="min-w-0">
            <div class="text-[12px] font-medium text-zinc-900 dark:text-zinc-100">
              Auto-restore highlights on revisit
            </div>
            <div class="text-[11px] text-zinc-500 dark:text-zinc-400 leading-snug">
              Optional site permission to repaint your highlights automatically
            </div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={autoRestore}
            data-testid="auto-restore-toggle"
            onClick={handleToggleAutoRestore}
            class={`relative inline-flex h-5 w-9 shrink-0 rounded-full transition-colors cursor-pointer ${
              autoRestore ? 'bg-emerald-500' : 'bg-zinc-300 dark:bg-zinc-700'
            }`}
          >
            <span
              class={`inline-block h-4 w-4 transform rounded-full bg-white shadow-xs transition-transform mt-0.5 ${
                autoRestore ? 'translate-x-4.5' : 'translate-x-0.5'
              }`}
            />
          </button>
        </div>

        {toggleError && (
          <div class="text-[11px] text-amber-700 dark:text-amber-300">
            {toggleError}
          </div>
        )}
      </section>

      {/* Footer */}
      <footer class="flex items-center justify-between px-1 text-[11px] text-zinc-500 dark:text-zinc-400">
        <span class="truncate max-w-[235px]" data-testid="connected-email">
          {userEmail || 'Connected'}
        </span>
        <button
          type="button"
          onClick={handleSignOut}
          data-testid="signout-btn"
          class="text-zinc-500 hover:text-zinc-900 dark:hover:text-zinc-100 font-medium cursor-pointer"
        >
          Sign out
        </button>
      </footer>
    </main>
  );
}
