import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { useNavigate, useParams } from 'react-router-dom';
import {
  LayoutList,
  Link2,
  Loader2,
  Puzzle,
  RefreshCw,
  Rows3,
  Rss,
  WifiOff,
  X,
} from 'lucide-react';
import { AppShell, type BreadcrumbItem } from '../components/AppShell';
import { ArticleRow, type RowDensity } from '../components/ArticleRow';
import { BrowserSaveGuideModal } from '../components/BrowserSaveGuideModal';
import { SaveUrlModal } from '../components/SaveUrlModal';
import { useApi } from '../lib/useApi';
import { useSidebar } from '../lib/sidebar';
import { useToast } from '../lib/toast';
import type {
  FeedSubscription,
  LibraryItem,
  LibrarySort,
  LibraryState,
  SourceType,
} from '../types/api';

type ListViewKind =
  | 'queue'
  | 'feeds'
  | 'all'
  | 'archive'
  | 'favorites'
  | 'tag'
  | 'source'
  | 'format';

type QueueSegment = 'unread' | 'read';

interface LibraryListPageProps {
  view: ListViewKind;
}

const VIEW_TITLE: Record<Exclude<ListViewKind, 'tag' | 'source' | 'format'>, string> = {
  queue: 'Queue',
  feeds: 'Feeds',
  all: 'All Library',
  archive: 'Archive',
  favorites: 'Favorites',
};

const FORMAT_LABELS: Record<string, string> = {
  articles: 'Articles',
  newsletters: 'Newsletters',
  pdfs: 'PDFs',
  youtube: 'YouTube',
  podcasts: 'Podcasts',
};

const SOURCE_TYPE_OPTIONS: Array<{ value: '' | SourceType; label: string }> = [
  { value: '', label: 'All types' },
  { value: 'web', label: 'Articles' },
  { value: 'x_article', label: 'X Articles' },
  { value: 'x_post', label: 'X Posts' },
  { value: 'wechat', label: 'WeChat' },
  { value: 'podcast', label: 'Podcasts' },
  { value: 'youtube', label: 'YouTube' },
  { value: 'pdf', label: 'PDFs' },
];

const SORT_OPTIONS: Array<{ value: LibrarySort; label: string }> = [
  { value: 'manual', label: 'Manual' },
  { value: 'date_added', label: 'Date added' },
  { value: 'length', label: 'Length' },
  { value: 'publish_date', label: 'Publish date' },
];

const TIP_DISMISSED_KEY = 'readerpod.queue.browserSaveTipDismissed';
const DENSITY_KEY = 'readerpod.queue.density';

function matchesFormatBucket(item: LibraryItem, bucket: string): boolean {
  const st = item.article.source_type;
  switch (bucket) {
    case 'articles':
      return st === 'web' || st === 'x_post' || st === 'x_article' || st === 'wechat' || st === 'epub';
    case 'newsletters':
      return item.saved_via === 'newsletter_forwarding';
    case 'pdfs':
      return st === 'pdf';
    case 'youtube':
      return st === 'youtube';
    case 'podcasts':
      return st === 'podcast';
    default:
      return true;
  }
}

export function LibraryListPage({ view }: LibraryListPageProps) {
  const api = useApi();
  const navigate = useNavigate();
  const { showToast } = useToast();
  const { queueUnreadCount: sidebarQueueUnread, setQueueUnreadCount } = useSidebar();
  const { tag: rawTag, domain: rawDomain, format: rawFormat } = useParams<{
    tag?: string;
    domain?: string;
    format?: string;
  }>();

  const activeTag = rawTag ? decodeURIComponent(rawTag) : undefined;
  const activeDomain = rawDomain ? decodeURIComponent(rawDomain).toLowerCase() : undefined;
  const activeFormat = rawFormat ? decodeURIComponent(rawFormat).toLowerCase() : undefined;

  const [items, setItems] = useState<LibraryItem[]>([]);
  const [highlightCounts, setHighlightCounts] = useState<Record<string, number>>({});
  const [subscriptions, setSubscriptions] = useState<FeedSubscription[]>([]);
  const [feedUrlInput, setFeedUrlInput] = useState('');
  const [subscribingFeed, setSubscribingFeed] = useState(false);

  const [segment, setSegment] = useState<QueueSegment>('unread');
  const [sourceType, setSourceType] = useState<'' | SourceType>('');
  const [sort, setSort] = useState<LibrarySort>(view === 'queue' ? 'manual' : 'date_added');
  const [density, setDensity] = useState<RowDensity>(() => {
    if (typeof window === 'undefined') return 'compact';
    try {
      return localStorage.getItem(DENSITY_KEY) === 'summary' ? 'summary' : 'compact';
    } catch {
      return 'compact';
    }
  });

  const [quickUrl, setQuickUrl] = useState('');
  const [quickSaving, setQuickSaving] = useState(false);
  const [tipDismissed, setTipDismissed] = useState<boolean>(() => {
    if (typeof window === 'undefined') return false;
    try {
      return localStorage.getItem(TIP_DISMISSED_KEY) === '1';
    } catch {
      return false;
    }
  });
  const [guideOpen, setGuideOpen] = useState(false);
  const [saveModalOpen, setSaveModalOpen] = useState(false);

  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [isOffline, setIsOffline] = useState(
    typeof navigator !== 'undefined' ? !navigator.onLine : false,
  );

  useEffect(() => {
    const onOnline = () => setIsOffline(false);
    const onOffline = () => setIsOffline(true);
    window.addEventListener('online', onOnline);
    window.addEventListener('offline', onOffline);
    return () => {
      window.removeEventListener('online', onOnline);
      window.removeEventListener('offline', onOffline);
    };
  }, []);

  const queryState: LibraryState | undefined = useMemo(() => {
    if (view === 'queue') return 'queue';
    if (view === 'feeds') return 'inbox';
    if (view === 'archive') return 'archive';
    return undefined;
  }, [view]);

  const loadItems = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const [listRes, notebookRes] = await Promise.all([
        api.listLibraryItems({
          state: queryState,
          favorite: view === 'favorites' ? true : undefined,
          tag: view === 'tag' ? activeTag : undefined,
          source_type: sourceType || undefined,
          sort,
          limit: 100,
        }),
        api.listAllNotebookAnnotations().catch(() => ({ items: [] })),
      ]);

      let fetched = listRes.items || [];
      if (view === 'source' && activeDomain) {
        fetched = fetched.filter(
          (i) => i.article.source_domain.replace(/^www\./, '').toLowerCase() === activeDomain,
        );
      } else if (view === 'format' && activeFormat) {
        fetched = fetched.filter((i) => matchesFormatBucket(i, activeFormat));
      }

      setItems(fetched);

      const counts: Record<string, number> = {};
      for (const entry of notebookRes.items || []) {
        const lid = entry.annotation.library_item_id;
        counts[lid] = (counts[lid] || 0) + 1;
      }
      setHighlightCounts(counts);

      if (view === 'feeds') {
        const subsRes = await api.listFeedSubscriptions().catch(() => ({ subscriptions: [] }));
        setSubscriptions(subsRes.subscriptions || []);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to load your library.');
    } finally {
      setLoading(false);
    }
  }, [api, queryState, view, activeTag, activeDomain, activeFormat, sourceType, sort]);

  useEffect(() => {
    void loadItems();
  }, [loadItems]);

  const visibleItems = useMemo(() => {
    if (view !== 'queue') return items;
    if (segment === 'read') {
      return items.filter((i) => i.is_completed || i.progress_ratio >= 0.95);
    }
    return items.filter((i) => !i.is_completed && i.progress_ratio < 0.95);
  }, [items, view, segment]);

  const queueUnreadCount = useMemo(() => {
    if (view !== 'queue' || loading || sourceType) return undefined;
    return items.filter((i) => !i.is_completed && i.progress_ratio < 0.95).length;
  }, [items, view, loading, sourceType]);

  const hasActiveFilter = Boolean(sourceType);
  const showBrowserSaveTip = view === 'queue' && segment === 'unread' && !tipDismissed && !hasActiveFilter;

  function dismissTip() {
    setTipDismissed(true);
    try {
      localStorage.setItem(TIP_DISMISSED_KEY, '1');
    } catch {
      // ignore
    }
  }

  function updateDensity(next: RowDensity) {
    setDensity(next);
    try {
      localStorage.setItem(DENSITY_KEY, next);
    } catch {
      // ignore
    }
  }

  async function handleQuickSave(e: React.FormEvent) {
    e.preventDefault();
    const raw = quickUrl.trim();
    if (!raw || quickSaving) return;
    const normalized = /^https?:\/\//i.test(raw) ? raw : `https://${raw}`;
    try {
      const parsed = new URL(normalized);
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
        showToast('Enter a valid http:// or https:// link');
        return;
      }
    } catch {
      showToast('Enter a valid article link');
      return;
    }

    setQuickSaving(true);
    try {
      const res = await api.importUrl({
        url: normalized,
        saved_via: 'manual',
      });
      setQuickUrl('');
      showToast(res.deduplicated ? 'Already in your library' : 'Saved to Queue');
      if (!res.deduplicated) {
        setItems((prev) => [
          res.library_item,
          ...prev.filter((i) => i.id !== res.library_item.id),
        ]);
        if (sourceType && typeof sidebarQueueUnread === 'number') {
          setQueueUnreadCount(sidebarQueueUnread + 1);
        }
      }
    } catch (err) {
      showToast(err instanceof Error ? err.message : 'Unable to save link');
    } finally {
      setQuickSaving(false);
    }
  }

  async function handleToggleRead(item: LibraryItem) {
    const currentlyRead = item.is_completed || item.progress_ratio >= 0.95;
    const readAction = currentlyRead ? 'mark_unread' : 'mark_read';
    const previous = items;
    setItems((prev) =>
      prev.map((i) =>
        i.id === item.id
          ? {
              ...i,
              is_completed: !currentlyRead,
              progress_ratio: currentlyRead ? 0 : 1,
            }
          : i,
      ),
    );
    try {
      const updated = await api.updateLibraryItem(item.id, {
        read_action: readAction,
        read_revision: item.read_revision,
      });
      setItems((prev) => prev.map((i) => (i.id === item.id ? updated : i)));
      showToast(currentlyRead ? 'Marked as unread' : 'Marked as read');
    } catch {
      setItems(previous);
      showToast('Could not update reading status');
    }
  }

  async function handleToggleArchive(item: LibraryItem) {
    const nextState: LibraryState = item.state === 'archive' ? 'queue' : 'archive';
    const previous = items;
    if (queryState && queryState !== nextState) {
      setItems((prev) => prev.filter((i) => i.id !== item.id));
    } else {
      setItems((prev) => prev.map((i) => (i.id === item.id ? { ...i, state: nextState } : i)));
    }
    try {
      await api.updateLibraryItem(item.id, { state: nextState });
      showToast(nextState === 'archive' ? 'Archived' : 'Moved to Queue');
    } catch {
      setItems(previous);
      showToast('Could not update item');
    }
  }

  async function handleToggleFavorite(item: LibraryItem) {
    const nextFav = !item.is_favorite;
    const previous = items;
    if (view === 'favorites' && !nextFav) {
      setItems((prev) => prev.filter((i) => i.id !== item.id));
    } else {
      setItems((prev) =>
        prev.map((i) => (i.id === item.id ? { ...i, is_favorite: nextFav } : i)),
      );
    }
    try {
      await api.updateLibraryItem(item.id, { is_favorite: nextFav });
      showToast(nextFav ? 'Added to Favorites' : 'Removed from Favorites');
    } catch {
      setItems(previous);
      showToast('Could not update favorite');
    }
  }

  async function handleDelete(item: LibraryItem) {
    const previous = items;
    setItems((prev) => prev.filter((i) => i.id !== item.id));
    try {
      await api.deleteLibraryItem(item.id);
      showToast('Removed from library');
    } catch {
      setItems(previous);
      showToast('Could not delete item');
    }
  }

  async function handleSubscribeFeed(e: React.FormEvent) {
    e.preventDefault();
    const cleaned = feedUrlInput.trim();
    if (!cleaned) return;
    setSubscribingFeed(true);
    try {
      const sub = await api.subscribeFeed(cleaned);
      setSubscriptions((prev) => [sub, ...prev.filter((s) => s.id !== sub.id)]);
      setFeedUrlInput('');
      showToast(`Subscribed to ${sub.title}`);
    } catch (err) {
      showToast(err instanceof Error ? err.message : 'Unable to subscribe to feed');
    } finally {
      setSubscribingFeed(false);
    }
  }

  const pageTitle = useMemo(() => {
    if (view === 'tag') return `#${activeTag || ''}`;
    if (view === 'source') return activeDomain || 'Source';
    if (view === 'format') return FORMAT_LABELS[activeFormat || ''] || 'Format';
    return VIEW_TITLE[view];
  }, [view, activeTag, activeDomain, activeFormat]);

  const breadcrumbs: BreadcrumbItem[] | undefined = useMemo(() => {
    if (
      view === 'all' ||
      view === 'tag' ||
      view === 'source' ||
      view === 'format'
    ) {
      return [{ label: 'Search', to: '/search' }, { label: pageTitle }];
    }
    return undefined;
  }, [view, pageTitle]);

  const emptyStateTitle = useMemo(() => {
    if (hasActiveFilter) return 'No items match your filters';
    if (view === 'queue') {
      if (segment === 'read') return 'No read articles yet';
      return items.length > 0 ? 'You’re all caught up' : 'No saved articles yet';
    }
    return `No items in ${pageTitle} yet`;
  }, [hasActiveFilter, view, segment, items.length, pageTitle]);

  return (
    <AppShell
      breadcrumbs={breadcrumbs}
      queueUnreadCount={queueUnreadCount}
      onOpenSaveModal={() => setSaveModalOpen(true)}
    >
      {/* Header Row: Title + Unread/Read Segmented Toggle + Sort/Filter/View Controls */}
      <header className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-3">
          <div className="flex items-baseline gap-2">
            <h1 className="text-[26px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
              {pageTitle}
            </h1>
            {!loading && (
              <span className="text-xs font-semibold tabular-nums text-[var(--text-faint)]">
                {visibleItems.length}
              </span>
            )}
          </div>

          {view === 'queue' && (
            <div
              role="tablist"
              aria-label="Queue reading status"
              data-testid="queue-segment-picker"
              className="inline-flex rounded-full bg-[var(--bg-control)] p-0.5"
            >
              {(['unread', 'read'] as const).map((seg) => {
                const active = segment === seg;
                return (
                  <button
                    key={seg}
                    type="button"
                    role="tab"
                    aria-selected={active}
                    data-testid={`queue-segment-${seg}`}
                    onClick={() => setSegment(seg)}
                    className={[
                      'rounded-full px-3.5 py-1 text-xs font-semibold capitalize transition-all',
                      active
                        ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                        : 'text-[var(--text-secondary)] hover:text-[var(--text-primary)]',
                    ].join(' ')}
                  >
                    {seg === 'unread' ? 'Unread' : 'Read'}
                  </button>
                );
              })}
            </div>
          )}
        </div>

        {/* Right Controls: Type Filter, Sort, Compact/Summary View */}
        <div className="flex flex-wrap items-center gap-2">
          <select
            aria-label="Content type filter"
            value={sourceType}
            onChange={(e) => setSourceType(e.target.value as '' | SourceType)}
            className="h-8 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:border-[var(--border-strong)] focus:outline-none"
          >
            {SOURCE_TYPE_OPTIONS.map((opt) => (
              <option key={opt.value || 'all'} value={opt.value}>
                {opt.label}
              </option>
            ))}
          </select>

          <select
            aria-label="Sort order"
            value={sort}
            onChange={(e) => setSort(e.target.value as LibrarySort)}
            className="h-8 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:border-[var(--border-strong)] focus:outline-none"
          >
            {SORT_OPTIONS.map((opt) => (
              <option key={opt.value} value={opt.value}>
                Sort: {opt.label}
              </option>
            ))}
          </select>

          <div
            role="group"
            aria-label="List density"
            className="inline-flex rounded-full bg-[var(--bg-control)] p-0.5"
          >
            <button
              type="button"
              onClick={() => updateDensity('compact')}
              aria-pressed={density === 'compact'}
              title="Compact view"
              data-testid="view-density-compact"
              className={[
                'flex h-7 items-center gap-1 rounded-full px-2.5 text-[11.5px] font-medium transition-all',
                density === 'compact'
                  ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs'
                  : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <Rows3 className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">Compact</span>
            </button>
            <button
              type="button"
              onClick={() => updateDensity('summary')}
              aria-pressed={density === 'summary'}
              title="Summary view"
              data-testid="view-density-summary"
              className={[
                'flex h-7 items-center gap-1 rounded-full px-2.5 text-[11.5px] font-medium transition-all',
                density === 'summary'
                  ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs'
                  : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <LayoutList className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">Summary</span>
            </button>
          </div>
        </div>
      </header>

      {/* Pocket-inspired Quick Inline URL Capture Bar on Queue */}
      {view === 'queue' && (
        <form
          onSubmit={handleQuickSave}
          className="mt-4 flex items-center gap-2 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-elevated)] px-3.5 py-2 transition-colors focus-within:border-[var(--accent-link)] focus-within:bg-[var(--bg-card)]"
        >
          <Link2 className="h-4 w-4 shrink-0 text-[var(--text-faint)]" />
          <input
            type="text"
            value={quickUrl}
            onChange={(e) => setQuickUrl(e.target.value)}
            placeholder="Enter or paste a link"
            aria-label="Enter or paste a link"
            data-testid="quick-save-url-input"
            className="min-w-0 flex-1 bg-transparent text-sm text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
          />
          <button
            type="submit"
            disabled={quickSaving || !quickUrl.trim()}
            className="inline-flex h-7 shrink-0 items-center gap-1.5 rounded-full bg-[var(--text-primary)] px-3.5 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90 disabled:opacity-35"
          >
            {quickSaving && <Loader2 className="h-3 w-3 animate-spin" />}
            Save
          </button>
        </form>
      )}

      {/* Offline Banner */}
      {isOffline && (
        <div
          role="status"
          className="rp-card mt-4 flex items-center gap-2.5 px-4 py-3 text-xs text-[var(--text-secondary)]"
        >
          <WifiOff className="h-4 w-4 shrink-0 text-amber-600 dark:text-amber-400" />
          <span>You’re offline. Saved articles will refresh when your connection returns.</span>
        </div>
      )}

      {/* Compact Dismissible Browser-Neutral Incoming Save Tip (`Save from your browser`) */}
      {showBrowserSaveTip && !loading && (
        <section
          aria-label="Browser saving tip"
          data-testid="browser-save-tip"
          className="mt-4 flex items-start justify-between gap-3 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-elevated)] px-4 py-3.5 sm:items-center sm:px-5"
        >
          <div className="flex items-start gap-3 sm:items-center">
            <div className="mt-0.5 flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-[var(--accent-link-bg)] text-[var(--accent-link)] sm:mt-0">
              <Puzzle className="h-4 w-4" />
            </div>
            <div className="min-w-0">
              <div className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                Save from your browser
              </div>
              <p className="mt-0.5 text-xs leading-relaxed text-[var(--text-secondary)]">
                Click the ReaderPod button in your browser toolbar, or press{' '}
                <kbd className="font-code rounded bg-[var(--bg-subtle)] px-1.5 py-0.5 text-[11px] ring-1 ring-[var(--border-hairline)]">
                  Alt+Shift+S
                </kbd>{' '}
                to save any page.
              </p>
            </div>
          </div>

          <div className="flex shrink-0 items-center gap-2">
            <button
              type="button"
              onClick={() => setGuideOpen(true)}
              data-testid="browser-save-tip-see-how"
              className="rounded-full bg-[var(--accent-link-bg)] px-3 py-1.5 text-xs font-semibold text-[var(--accent-link)] transition-opacity hover:opacity-85"
            >
              See how
            </button>
            <button
              type="button"
              onClick={dismissTip}
              aria-label="Dismiss save from your browser tip"
              data-testid="browser-save-tip-dismiss"
              className="rounded-full p-1.5 text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <X className="h-3.5 w-3.5" />
            </button>
          </div>
        </section>
      )}

      {/* Feeds subscriptions card */}
      {view === 'feeds' && (
        <section
          aria-label="Feed subscriptions"
          className="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-elevated)] px-4 py-3 sm:px-5"
        >
          <div className="flex flex-wrap items-center gap-2 text-xs text-[var(--text-secondary)]">
            <Rss className="h-4 w-4 text-[var(--accent-link)]" />
            <span className="font-semibold text-[var(--text-primary)]">
              {subscriptions.length} active subscription{subscriptions.length === 1 ? '' : 's'}
            </span>
            {subscriptions.slice(0, 4).map((sub) => (
              <span
                key={sub.id}
                className="rounded-full bg-[var(--bg-subtle)] px-2.5 py-0.5 text-[11px] font-medium text-[var(--text-secondary)]"
              >
                {sub.title}
              </span>
            ))}
          </div>
          <form onSubmit={handleSubscribeFeed} className="flex w-full items-center gap-1.5 sm:w-auto">
            <input
              type="url"
              value={feedUrlInput}
              onChange={(e) => setFeedUrlInput(e.target.value)}
              placeholder="Follow RSS or Atom URL…"
              className="h-8 min-w-0 flex-1 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-subtle)] px-3 text-xs text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:border-[var(--accent-link)] focus:bg-[var(--bg-card)] focus:outline-none sm:w-56 sm:flex-none"
            />
            <button
              type="submit"
              disabled={subscribingFeed || !feedUrlInput.trim()}
              className="h-8 rounded-full bg-[var(--text-primary)] px-3.5 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90 disabled:opacity-40"
            >
              Follow
            </button>
          </form>
        </section>
      )}

      {/* Grouped Surface List Container */}
      <div className="mt-4">
        {loading ? (
          <div className="rp-card divide-y divide-[var(--border-hairline)]">
            {[0, 1, 2, 3, 4].map((row) => (
              <div key={row} className="flex items-center gap-3.5 px-5 py-4">
                <div className="h-10 w-10 animate-pulse rounded-xl bg-[var(--bg-control)]" />
                <div className="flex-1 space-y-2">
                  <div className="h-4 w-3/5 animate-pulse rounded bg-[var(--bg-control)]" />
                  <div className="h-3 w-2/5 animate-pulse rounded bg-[var(--bg-control)]" />
                </div>
              </div>
            ))}
          </div>
        ) : error ? (
          <div className="rp-card p-8 text-center">
            <p className="text-sm font-semibold text-[var(--text-primary)]">{error}</p>
            <button
              type="button"
              onClick={() => void loadItems()}
              className="mt-4 inline-flex items-center gap-1.5 rounded-full bg-[var(--text-primary)] px-4 py-2 text-xs font-semibold text-[var(--bg-card)] hover:opacity-90"
            >
              <RefreshCw className="h-3.5 w-3.5" />
              Retry
            </button>
          </div>
        ) : visibleItems.length === 0 ? (
          <div className="rp-card px-6 py-14 text-center" data-testid="queue-empty-state">
            <h2 className="text-[16px] font-semibold text-[var(--text-primary)]">
              {emptyStateTitle}
            </h2>

            {hasActiveFilter ? (
              <button
                type="button"
                onClick={() => setSourceType('')}
                className="mt-4 rounded-full border border-[var(--border-strong)] px-4 py-2 text-xs font-semibold text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)]"
              >
                Clear Filters
              </button>
            ) : view === 'queue' && segment === 'unread' ? (
              <div className="mt-4 flex flex-col items-center gap-2.5">
                <button
                  type="button"
                  onClick={() => setSaveModalOpen(true)}
                  className="inline-flex h-10 items-center rounded-full bg-[var(--text-primary)] px-5 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90"
                >
                  Enter or paste a link
                </button>
                <button
                  type="button"
                  onClick={() => setGuideOpen(true)}
                  className="text-xs font-medium text-[var(--accent-link)] hover:underline"
                >
                  See how to save from your browser
                </button>
              </div>
            ) : null}
          </div>
        ) : (
          <div
            role="list"
            aria-label={`${pageTitle} articles`}
            className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs"
          >
            {visibleItems.map((item) => (
              <div role="listitem" key={item.id}>
                <ArticleRow
                  item={item}
                  highlightCount={highlightCounts[item.id] || 0}
                  density={density}
                  onToggleRead={(it) => void handleToggleRead(it)}
                  onToggleArchive={(it) => void handleToggleArchive(it)}
                  onToggleFavorite={(it) => void handleToggleFavorite(it)}
                  onDelete={(it) => void handleDelete(it)}
                  onTagClick={(tag) => navigate(`/tag/${encodeURIComponent(tag)}`)}
                />
              </div>
            ))}
          </div>
        )}
      </div>

      <SaveUrlModal
        open={saveModalOpen}
        onClose={() => setSaveModalOpen(false)}
        onSaved={(savedItem, deduplicated) => {
          showToast(deduplicated ? 'Already in your library' : 'Saved to Queue');
          if (!deduplicated) {
            if (view === 'queue' || !queryState) {
              setItems((prev) => [savedItem, ...prev.filter((i) => i.id !== savedItem.id)]);
            }
            if ((view !== 'queue' || sourceType) && typeof sidebarQueueUnread === 'number') {
              setQueueUnreadCount(sidebarQueueUnread + 1);
            }
          }
        }}
      />

      <BrowserSaveGuideModal open={guideOpen} onClose={() => setGuideOpen(false)} />
    </AppShell>
  );
}
