import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { useNavigate, useParams } from 'react-router-dom';
import {
  ChevronDown,
  LayoutList,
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
  const [totalNotebookAnnotations, setTotalNotebookAnnotations] = useState<number | undefined>(
    undefined,
  );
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
      const nbItems = notebookRes.items || [];
      for (const entry of nbItems) {
        const lid = entry.annotation.library_item_id;
        counts[lid] = (counts[lid] || 0) + 1;
      }
      setHighlightCounts(counts);
      setTotalNotebookAnnotations(nbItems.length);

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
      view === 'favorites' ||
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
      notebookEntryCount={totalNotebookAnnotations}
      onOpenSaveModal={() => setSaveModalOpen(true)}
    >
      {/* Clean Single Header Bar: Title + Unread/Read Tabs on Left; Subtle Controls on Right */}
      <header className="flex flex-wrap items-center justify-between gap-3 pb-4">
        <div className="flex flex-wrap items-center gap-3.5">
          <div className="flex items-baseline gap-2">
            <h1 className="text-[28px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
              {pageTitle}
            </h1>
            {!loading && (
              <span className="text-[13px] font-medium tabular-nums text-[var(--text-faint)]">
                {visibleItems.length}
              </span>
            )}
          </div>

          {view === 'queue' && (
            <div
              role="tablist"
              aria-label="Queue reading status"
              data-testid="queue-segment-picker"
              className="inline-flex rounded-lg bg-[var(--bg-subtle)] p-0.5"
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
                      'rounded-md px-3 py-1 text-xs font-semibold capitalize transition-all',
                      active
                        ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                        : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
                    ].join(' ')}
                  >
                    {seg === 'unread' ? 'Unread' : 'Read'}
                  </button>
                );
              })}
            </div>
          )}
        </div>

        {/* Right Controls: Understated Custom-Styled Filter, Sort, Density */}
        <div className="flex flex-wrap items-center gap-2">
          <div className="relative inline-flex items-center">
            <select
              aria-label="Content type filter"
              value={sourceType}
              onChange={(e) => setSourceType(e.target.value as '' | SourceType)}
              className={[
                'h-8 cursor-pointer appearance-none rounded-lg border border-[var(--border-hairline)] pl-2.5 pr-7 text-xs font-medium transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] focus:border-[var(--border-strong)] focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]/30',
                sourceType
                  ? 'bg-[var(--bg-subtle)] text-[var(--text-primary)]'
                  : 'bg-[var(--bg-card)] text-[var(--text-secondary)]',
              ].join(' ')}
            >
              {SOURCE_TYPE_OPTIONS.map((opt) => (
                <option key={opt.value || 'all'} value={opt.value}>
                  {opt.label}
                </option>
              ))}
            </select>
            <ChevronDown
              aria-hidden="true"
              className="pointer-events-none absolute right-2 h-3.5 w-3.5 text-[var(--text-faint)]"
            />
          </div>

          <div className="relative inline-flex items-center">
            <select
              aria-label="Sort order"
              value={sort}
              onChange={(e) => setSort(e.target.value as LibrarySort)}
              className="h-8 cursor-pointer appearance-none rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-card)] pl-2.5 pr-7 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] focus:border-[var(--border-strong)] focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]/30"
            >
              {SORT_OPTIONS.map((opt) => (
                <option key={opt.value} value={opt.value}>
                  {opt.label}
                </option>
              ))}
            </select>
            <ChevronDown
              aria-hidden="true"
              className="pointer-events-none absolute right-2 h-3.5 w-3.5 text-[var(--text-faint)]"
            />
          </div>

          <div
            role="group"
            aria-label="List density"
            className="inline-flex rounded-lg bg-[var(--bg-subtle)] p-0.5"
          >
            <button
              type="button"
              onClick={() => updateDensity('compact')}
              aria-pressed={density === 'compact'}
              title="Compact view"
              data-testid="view-density-compact"
              className={[
                'flex h-7 w-7 items-center justify-center rounded-md transition-all',
                density === 'compact'
                  ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                  : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <Rows3 className="h-3.5 w-3.5" />
            </button>
            <button
              type="button"
              onClick={() => updateDensity('summary')}
              aria-pressed={density === 'summary'}
              title="Summary view"
              data-testid="view-density-summary"
              className={[
                'flex h-7 w-7 items-center justify-center rounded-md transition-all',
                density === 'summary'
                  ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                  : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <LayoutList className="h-3.5 w-3.5" />
            </button>
          </div>
        </div>
      </header>

      {/* Offline Notice */}
      {isOffline && (
        <div
          role="status"
          className="mb-4 flex items-center gap-2.5 rounded-xl bg-[var(--bg-subtle)] px-3.5 py-2.5 text-xs text-[var(--text-secondary)]"
        >
          <WifiOff className="h-3.5 w-3.5 shrink-0 text-amber-600 dark:text-amber-400" />
          <span>You’re offline. Saved articles will refresh when your connection returns.</span>
        </div>
      )}

      {/* Ultra-Quiet 1-Line Browser-Neutral Tip Strip (never louder than articles) */}
      {showBrowserSaveTip && !loading && (
        <section
          aria-label="Browser saving tip"
          data-testid="browser-save-tip"
          className="mb-3 flex items-center justify-between gap-3 rounded-xl bg-[var(--bg-subtle)]/75 px-3.5 py-2 text-xs text-[var(--text-secondary)]"
        >
          <div className="flex min-w-0 items-center gap-2">
            <img
              src="/app-icon.png"
              alt=""
              aria-hidden="true"
              width={20}
              height={20}
              className="h-5 w-5 shrink-0 rounded-[5px] object-cover ring-1 ring-black/10 dark:ring-white/15"
            />
            <p className="truncate">
              <span className="font-medium text-[var(--text-primary)]">Save from your browser</span>
              <span className="hidden sm:inline">
                {' '}— click the toolbar button or press{' '}
                <kbd className="font-code rounded bg-[var(--bg-card)] px-1 py-0.5 text-[10.5px] ring-1 ring-[var(--border-hairline)]">
                  Alt+Shift+S
                </kbd>
                .
              </span>
            </p>
          </div>

          <div className="flex shrink-0 items-center gap-2">
            <button
              type="button"
              onClick={() => setGuideOpen(true)}
              data-testid="browser-save-tip-see-how"
              className="font-semibold text-[var(--accent-link)] transition-opacity hover:opacity-80"
            >
              See how
            </button>
            <button
              type="button"
              onClick={dismissTip}
              aria-label="Dismiss save from your browser tip"
              data-testid="browser-save-tip-dismiss"
              className="rounded-md p-1 text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <X className="h-3.5 w-3.5" />
            </button>
          </div>
        </section>
      )}

      {/* Feeds Subscriptions Strip (un-boxed hairline bar) */}
      {view === 'feeds' && (
        <section
          aria-label="Feed subscriptions"
          className="flex flex-wrap items-center justify-between gap-3 border-t border-[var(--border-hairline)] py-3.5"
        >
          <div className="flex flex-wrap items-center gap-2 text-xs text-[var(--text-secondary)]">
            <Rss className="h-3.5 w-3.5 text-[var(--accent-link)]" />
            <span className="font-medium text-[var(--text-primary)]">
              {subscriptions.length} active subscription{subscriptions.length === 1 ? '' : 's'}
            </span>
            {subscriptions.slice(0, 4).map((sub) => (
              <span
                key={sub.id}
                className="rounded-md bg-[var(--bg-subtle)] px-2 py-0.5 text-[11px] font-medium text-[var(--text-secondary)]"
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
              className="h-8 min-w-0 flex-1 rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 px-3 text-xs text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:border-[var(--accent-link)] focus:bg-[var(--bg-card)] focus:outline-none sm:w-56 sm:flex-none"
            />
            <button
              type="submit"
              disabled={subscribingFeed || !feedUrlInput.trim()}
              className="h-8 rounded-lg bg-[var(--text-primary)] px-3.5 text-xs font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90 disabled:opacity-35"
            >
              Follow
            </button>
          </form>
        </section>
      )}

      {/* Un-Boxed Editorial List Directly on Main Canvas */}
      <div>
        {loading ? (
          <div className="divide-y divide-[var(--border-hairline)] border-t border-[var(--border-hairline)]">
            {[0, 1, 2, 3, 4].map((row) => (
              <div key={row} className="space-y-2.5 py-4.5">
                <div className="h-3 w-44 animate-pulse rounded bg-[var(--bg-subtle)]" />
                <div className="h-5 w-3/4 animate-pulse rounded bg-[var(--bg-subtle)]" />
              </div>
            ))}
          </div>
        ) : error ? (
          <div className="border-t border-[var(--border-hairline)] py-12 text-center">
            <p className="text-sm font-semibold text-[var(--text-primary)]">{error}</p>
            <button
              type="button"
              onClick={() => void loadItems()}
              className="mt-4 inline-flex items-center gap-1.5 rounded-full bg-[var(--text-primary)] px-4 py-2 text-xs font-semibold text-[var(--bg-canvas)] hover:opacity-90"
            >
              <RefreshCw className="h-3.5 w-3.5" />
              Retry
            </button>
          </div>
        ) : visibleItems.length === 0 ? (
          <div
            className="border-t border-[var(--border-hairline)] px-4 py-16 text-center"
            data-testid="queue-empty-state"
          >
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
                  className="inline-flex h-9 items-center rounded-full bg-[var(--text-primary)] px-5 text-xs font-semibold text-[var(--bg-canvas)] transition-opacity hover:opacity-90"
                >
                  Save a link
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
            className="divide-y divide-[var(--border-hairline)] border-t border-[var(--border-hairline)]"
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
