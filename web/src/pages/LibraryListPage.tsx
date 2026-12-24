import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { useNavigate, useParams } from 'react-router-dom';
import {
  Archive,
  BookOpen,
  ChevronDown,
  FileText,
  Globe,
  Layers,
  LayoutList,
  Library,
  Plus,
  RefreshCw,
  Rows3,
  Rss,
  Star,
  WifiOff,
  X,
} from 'lucide-react';
import { AppShell, type BreadcrumbItem } from '../components/AppShell';
import { ArticleRow, type RowDensity } from '../components/ArticleRow';
import { BrowserSaveGuideModal } from '../components/BrowserSaveGuideModal';
import { SaveUrlModal } from '../components/SaveUrlModal';
import { SegmentedTabs } from '../components/SegmentedTabs';
import { getTagTone } from '../lib/tagColors';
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
  const [availableTags, setAvailableTags] = useState<string[]>([]);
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
      const [listRes, notebookRes, tagsRes] = await Promise.all([
        api.listLibraryItems({
          state: queryState,
          favorite: view === 'favorites' ? true : undefined,
          tag: view === 'tag' ? activeTag : undefined,
          source_type: sourceType || undefined,
          sort,
          limit: 100,
        }),
        api.listAllNotebookAnnotations().catch(() => ({ items: [] })),
        api.listTags().catch(() => ({ tags: [] })),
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

      const tagSet = new Set<string>();
      for (const t of tagsRes.tags || []) tagSet.add(t.name);
      for (const it of fetched) {
        for (const t of it.tags || []) tagSet.add(t);
      }
      setAvailableTags(Array.from(tagSet));

      const counts: Record<string, number> = {};
      const nbItems = notebookRes.items || [];
      for (const entry of nbItems) {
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

  const queueUnreadTotal = useMemo(
    () => items.filter((i) => !i.is_completed && i.progress_ratio < 0.95).length,
    [items],
  );
  const queueReadTotal = useMemo(
    () => items.filter((i) => i.is_completed || i.progress_ratio >= 0.95).length,
    [items],
  );

  const queueUnreadCount = useMemo(() => {
    if (view !== 'queue' || loading || sourceType) return undefined;
    return queueUnreadTotal;
  }, [view, loading, sourceType, queueUnreadTotal]);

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

  async function handleUpdateTags(item: LibraryItem, nextTags: string[]) {
    const previous = items;
    const stillMatchesTagView =
      view !== 'tag' || !activeTag || nextTags.includes(activeTag.toLowerCase());
    if (stillMatchesTagView) {
      setItems((prev) => prev.map((i) => (i.id === item.id ? { ...i, tags: nextTags } : i)));
    } else {
      setItems((prev) => prev.filter((i) => i.id !== item.id));
    }
    setAvailableTags((prev) => Array.from(new Set([...prev, ...nextTags])));
    try {
      const updated = await api.updateLibraryItem(item.id, { tags: nextTags });
      if (stillMatchesTagView) {
        setItems((prev) => prev.map((i) => (i.id === item.id ? updated : i)));
      }
    } catch {
      setItems(previous);
      showToast('Could not update tags');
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
    if (view === 'tag') return activeTag || 'Tag';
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

  const viewIcon = (() => {
    if (view === 'tag' && activeTag) {
      const tone = getTagTone(activeTag);
      return (
        <span
          aria-hidden="true"
          className={`h-2.5 w-2.5 shrink-0 rounded-full ${tone.dotClass}`}
        />
      );
    }
    const Icon =
      view === 'queue'
        ? Layers
        : view === 'feeds'
          ? Rss
          : view === 'archive'
            ? Archive
            : view === 'favorites'
              ? Star
              : view === 'source'
                ? Globe
                : view === 'format'
                  ? FileText
                  : Library;
    return (
      <Icon
        aria-hidden="true"
        className="hidden h-4 w-4 shrink-0 text-[var(--text-secondary)] sm:inline-block"
      />
    );
  })();

  const topbar = (
    <>
      <div className="flex min-w-0 items-center gap-2.5 sm:gap-3">
        <div className="flex shrink-0 items-center gap-2">
          {viewIcon}
          <h1 className="whitespace-nowrap text-[14.5px] font-semibold tracking-[-0.015em] text-[var(--text-primary)] sm:text-[15px]">
            {pageTitle}
          </h1>
          {view !== 'queue' && !loading && (
            <span className="inline-flex h-[20px] items-center rounded-md bg-[var(--bg-subtle)] px-1.5 text-[11px] font-medium tabular-nums text-[var(--text-muted)]">
              {visibleItems.length}
            </span>
          )}
        </div>

        {view === 'queue' && (
          <>
            <span
              aria-hidden="true"
              className="h-4 w-px shrink-0 bg-[var(--border-hairline)]"
            />
            <SegmentedTabs<QueueSegment>
              ariaLabel="Queue reading status"
              data-testid="queue-segment-picker"
              size="sm"
              hideCountsOnMobile
              value={segment}
              onChange={setSegment}
              items={[
                {
                  id: 'unread',
                  label: 'Unread',
                  count: !loading ? queueUnreadTotal : undefined,
                  testId: 'queue-segment-unread',
                },
                {
                  id: 'read',
                  label: 'Read',
                  count: !loading ? queueReadTotal : undefined,
                  testId: 'queue-segment-read',
                },
              ]}
            />
          </>
        )}
      </div>

      {/* Right Controls: Crisp shadcn/ui outline buttons & recessed density toggle */}
      <div className="flex shrink-0 items-center gap-1.5">
        <div
          className={[
            'relative inline-flex h-[30px] items-center gap-1 rounded-md border px-2 text-[11.5px] font-medium shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-[var(--accent-link)] sm:px-2.5 sm:text-[12px]',
            sourceType
              ? 'border-[var(--border-strong)] bg-[var(--bg-subtle)] text-[var(--text-primary)]'
              : 'border-[var(--border-strong)] bg-[var(--bg-card)] text-[var(--text-primary)]',
          ].join(' ')}
        >
          <span className="pointer-events-none select-none whitespace-nowrap">
            {SOURCE_TYPE_OPTIONS.find((opt) => opt.value === sourceType)?.label ?? 'All types'}
          </span>
          <ChevronDown
            aria-hidden="true"
            className="pointer-events-none h-3 w-3 shrink-0 text-[var(--text-muted)]"
          />
          <select
            aria-label="Content type filter"
            value={sourceType}
            onChange={(e) => setSourceType(e.target.value as '' | SourceType)}
            className="absolute inset-0 h-full w-full cursor-pointer opacity-0"
          >
            {SOURCE_TYPE_OPTIONS.map((opt) => (
              <option key={opt.value || 'all'} value={opt.value}>
                {opt.label}
              </option>
            ))}
          </select>
        </div>

        <div className="relative inline-flex h-[30px] items-center gap-1 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-2 text-[11.5px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-[var(--accent-link)] sm:px-2.5 sm:text-[12px]">
          <span className="pointer-events-none select-none whitespace-nowrap">
            {SORT_OPTIONS.find((opt) => opt.value === sort)?.label ?? 'Manual'}
          </span>
          <ChevronDown
            aria-hidden="true"
            className="pointer-events-none h-3 w-3 shrink-0 text-[var(--text-muted)]"
          />
          <select
            aria-label="Sort order"
            value={sort}
            onChange={(e) => setSort(e.target.value as LibrarySort)}
            className="absolute inset-0 h-full w-full cursor-pointer opacity-0"
          >
            {SORT_OPTIONS.map((opt) => (
              <option key={opt.value} value={opt.value}>
                {opt.label}
              </option>
            ))}
          </select>
        </div>

        <div
          role="group"
          aria-label="List density"
          className="hidden h-[30px] items-center rounded-lg bg-[var(--bg-subtle)] p-[3px] ring-1 ring-inset ring-[var(--border-hairline)] sm:inline-flex"
        >
          <button
            type="button"
            onClick={() => updateDensity('compact')}
            aria-pressed={density === 'compact'}
            title="Compact view"
            data-testid="view-density-compact"
            className={[
              'flex h-[24px] w-[26px] items-center justify-center rounded-[5px] transition-all',
              density === 'compact'
                ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.08)] ring-1 ring-black/[0.06] dark:bg-[var(--bg-active)] dark:ring-white/[0.10]'
                : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
            ].join(' ')}
          >
            <Rows3 className="h-3.5 w-3.5" />
          </button>
          <button
            type="button"
            onClick={() => updateDensity('summary')}
            aria-pressed={density === 'summary'}
            title="Show notes"
            data-testid="view-density-summary"
            className={[
              'flex h-[24px] w-[26px] items-center justify-center rounded-[5px] transition-all',
              density === 'summary'
                ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.08)] ring-1 ring-black/[0.06] dark:bg-[var(--bg-active)] dark:ring-white/[0.10]'
                : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
            ].join(' ')}
          >
            <LayoutList className="h-3.5 w-3.5" />
          </button>
        </div>

        <button
          type="button"
          onClick={() => setSaveModalOpen(true)}
          aria-label="Save Link"
          title="Save Link"
          className="hidden h-[30px] w-[30px] items-center justify-center rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] lg:inline-flex"
        >
          <Plus className="h-3.5 w-3.5" />
        </button>
      </div>
    </>
  );

  return (
    <AppShell
      header={topbar}
      breadcrumbs={breadcrumbs}
      queueUnreadCount={queueUnreadCount}
      onOpenSaveModal={() => setSaveModalOpen(true)}
    >

      {/* Offline Notice */}
      {isOffline && (
        <div
          role="status"
          className="mb-4 flex items-center gap-2.5 rounded-xl border border-[var(--status-warning-border)] bg-[var(--status-warning-bg)] px-3.5 py-2.5 text-xs text-[var(--status-warning-fg)]"
        >
          <WifiOff className="h-3.5 w-3.5 shrink-0" />
          <span>You’re offline. Saved articles will refresh when your connection returns.</span>
        </div>
      )}

      {/* Ultra-Quiet Borderless Single-Line Browser Tip (zero box chrome) */}
      {showBrowserSaveTip && !loading && (
        <section
          aria-label="Browser saving tip"
          data-testid="browser-save-tip"
          className="mb-1 flex items-center justify-between gap-3 border-b border-[var(--border-hairline)] pb-3 text-[12px] text-[var(--text-muted)]"
        >
          <p className="truncate">
            <span>Save from your browser</span>
            <span className="hidden sm:inline"> · click the toolbar button or press Alt+Shift+S</span>
          </p>

          <div className="flex shrink-0 items-center gap-2.5">
            <button
              type="button"
              onClick={() => setGuideOpen(true)}
              data-testid="browser-save-tip-see-how"
              className="font-medium text-[var(--text-primary)] hover:underline"
            >
              See how
            </button>
            <button
              type="button"
              onClick={dismissTip}
              aria-label="Dismiss save from your browser tip"
              data-testid="browser-save-tip-dismiss"
              className="rounded p-0.5 text-[var(--text-faint)] transition-colors hover:text-[var(--text-primary)]"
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
              className="h-8 min-w-0 flex-1 rounded-lg border border-[var(--border-hairline)] bg-[var(--bg-card)] px-3 text-xs text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-brand)] focus:outline-none focus:ring-2 focus:ring-[var(--accent-brand-soft)] sm:w-56 sm:flex-none"
            />
            <button
              type="submit"
              disabled={subscribingFeed || !feedUrlInput.trim()}
              className="h-8 rounded-lg bg-[var(--accent-brand)] px-3.5 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-40"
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
          <div className="border-t border-[var(--border-hairline)] py-14 text-center">
            <p className="text-sm font-semibold text-[var(--text-primary)]">{error}</p>
            <button
              type="button"
              onClick={() => void loadItems()}
              className="mt-4 inline-flex items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-4 py-2 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)]"
            >
              <RefreshCw className="h-3.5 w-3.5" />
              Retry
            </button>
          </div>
        ) : visibleItems.length === 0 ? (
          <div
            className="border-t border-[var(--border-hairline)] px-4 py-20 text-center"
            data-testid="queue-empty-state"
          >
            <div className="mx-auto mb-4 flex h-11 w-11 items-center justify-center rounded-2xl bg-[var(--accent-brand-soft)] text-[var(--accent-link)]">
              <BookOpen className="h-5 w-5" aria-hidden="true" />
            </div>
            <h2 className="font-editorial text-[20px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              {emptyStateTitle}
            </h2>
            <p className="mx-auto mt-1.5 max-w-sm text-[13.5px] leading-relaxed text-[var(--text-secondary)]">
              {hasActiveFilter
                ? 'Try switching content types or clearing your active filter.'
                : view === 'queue' && segment === 'unread'
                  ? 'Save essays, newsletters, and web articles to read calmly across Web, iPhone, and iPad.'
                  : view === 'feeds'
                    ? 'Follow RSS or Atom feeds above to bring new writing into one quiet inbox.'
                    : 'Items you organize here will stay synced across your library.'}
            </p>

            {hasActiveFilter ? (
              <button
                type="button"
                onClick={() => setSourceType('')}
                className="mt-5 rounded-full border border-[var(--border-strong)] bg-[var(--bg-card)] px-4 py-2 text-xs font-semibold text-[var(--text-primary)] transition-colors hover:bg-[var(--bg-hover)]"
              >
                Clear Filters
              </button>
            ) : view === 'queue' && segment === 'unread' ? (
              <div className="mt-5 flex flex-col items-center gap-3">
                <button
                  type="button"
                  onClick={() => setSaveModalOpen(true)}
                  className="inline-flex h-9 items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-5 text-xs font-semibold text-[var(--accent-brand-fg)] shadow-xs transition-colors hover:bg-[var(--accent-brand-hover)] active:scale-[0.98]"
                >
                  <Plus className="h-3.5 w-3.5 stroke-[2.5]" aria-hidden="true" />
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
            className="divide-y divide-[var(--border-hairline)]"
          >
            {visibleItems.map((item) => (
              <div role="listitem" key={item.id}>
                <ArticleRow
                  item={item}
                  highlightCount={highlightCounts[item.id] || 0}
                  density={density}
                  availableTags={availableTags}
                  onToggleRead={(it) => void handleToggleRead(it)}
                  onToggleArchive={(it) => void handleToggleArchive(it)}
                  onToggleFavorite={(it) => void handleToggleFavorite(it)}
                  onUpdateTags={(it, nextTags) => void handleUpdateTags(it, nextTags)}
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
