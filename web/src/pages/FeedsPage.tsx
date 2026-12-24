import { useCallback, useEffect, useMemo, useState } from 'react';
import { Link, useNavigate, useParams, useSearchParams } from 'react-router-dom';
import {
  AlertTriangle,
  ArrowUpRight,
  BookmarkCheck,
  BookmarkPlus,
  ChevronRight,
  Clock,
  ExternalLink,
  Inbox,
  LayoutList,
  Loader2,
  Plus,
  RefreshCw,
  Rows3,
  Rss,
  Search,
  Sparkles,
  Trash2,
} from 'lucide-react';
import { AddFeedModal } from '../components/AddFeedModal';
import { AppShell, type BreadcrumbItem } from '../components/AppShell';
import { ArticleRow, type RowDensity } from '../components/ArticleRow';
import { SaveUrlModal } from '../components/SaveUrlModal';
import { SegmentedTabs } from '../components/SegmentedTabs';
import { isBillingOriginAvailable } from '../lib/billingOrigin';
import {
  estimateReadingMinutes,
  formatPublishDate,
  formatRelativeTime,
  getDomainMonogram,
  getDomainMonogramStyle,
} from '../lib/format';
import { sanitizeHttpUrl } from '../lib/highlightRenderer';
import { useApi } from '../lib/useApi';
import { useToast } from '../lib/toast';
import type {
  FeedSubscription,
  FeedSubscriptionArticle,
  FeedSubscriptionArticlesResponse,
  LibraryItem,
} from '../types/api';

type FeedsTab = 'inbox' | 'following';
const DENSITY_KEY = 'readerpod.queue.density';

function extractHostname(rawUrl?: string | null): string {
  if (!rawUrl) return '';
  try {
    return new URL(rawUrl).hostname.replace(/^www\./i, '').toLowerCase();
  } catch {
    return rawUrl.replace(/^https?:\/\//i, '').replace(/^www\./i, '').split('/')[0].toLowerCase();
  }
}

/**
 * First-class Feeds & Subscriptions workspace (`/feeds` & `/feeds/:subscriptionId`).
 * Combines Matter's quiet `Inbox | Following` triage mental model with Substack's
 * source filtering and ReaderPod's full feed subscription management lifecycle.
 */
export function FeedsPage() {
  const api = useApi();
  const navigate = useNavigate();
  const { showToast } = useToast();
  const { subscriptionId } = useParams<{ subscriptionId?: string }>();
  const [searchParams, setSearchParams] = useSearchParams();

  const activeTab: FeedsTab = searchParams.get('tab') === 'following' ? 'following' : 'inbox';

  const [inboxItems, setInboxItems] = useState<LibraryItem[]>([]);
  const [highlightCounts, setHighlightCounts] = useState<Record<string, number>>({});
  const [availableTags, setAvailableTags] = useState<string[]>([]);
  const [subscriptions, setSubscriptions] = useState<FeedSubscription[]>([]);
  const [subscriptionLimit, setSubscriptionLimit] = useState<number | null>(null);
  const [selectedSourceDomain, setSelectedSourceDomain] = useState<string | null>(null);
  const [subFilterQuery, setSubFilterQuery] = useState('');
  const [density, setDensity] = useState<RowDensity>(() => {
    if (typeof window === 'undefined') return 'compact';
    try {
      return localStorage.getItem(DENSITY_KEY) === 'summary' ? 'summary' : 'compact';
    } catch {
      return 'compact';
    }
  });

  function updateDensity(next: RowDensity) {
    setDensity(next);
    try {
      localStorage.setItem(DENSITY_KEY, next);
    } catch {
      // ignore
    }
  }

  // Feed Detail state (`/feeds/:subscriptionId`)
  const [feedDetail, setFeedDetail] = useState<FeedSubscriptionArticlesResponse | null>(null);
  const [loadingDetail, setLoadingDetail] = useState(false);
  const [savingArticleUrl, setSavingArticleUrl] = useState<string | null>(null);

  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [addFeedOpen, setAddFeedOpen] = useState(false);
  const [saveModalOpen, setSaveModalOpen] = useState(false);
  const [unsubscribingId, setUnsubscribingId] = useState<string | null>(null);

  const loadWorkspace = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const [inboxRes, subsRes, nbRes, tagsRes] = await Promise.all([
        api.listLibraryItems({ state: 'inbox', sort: 'date_added', limit: 100 }),
        api.listFeedSubscriptions(),
        api.listAllNotebookAnnotations().catch(() => ({ items: [] })),
        api.listTags().catch(() => ({ tags: [] })),
      ]);

      setInboxItems(inboxRes.items || []);
      setSubscriptions(subsRes.subscriptions || []);
      setSubscriptionLimit(
        typeof subsRes.subscription_limit === 'number' ? subsRes.subscription_limit : null,
      );

      const counts: Record<string, number> = {};
      for (const entry of nbRes.items || []) {
        const lid = entry.annotation.library_item_id;
        counts[lid] = (counts[lid] || 0) + 1;
      }
      setHighlightCounts(counts);

      const tagSet = new Set<string>();
      for (const t of tagsRes.tags || []) tagSet.add(t.name);
      for (const it of inboxRes.items || []) {
        for (const t of it.tags || []) tagSet.add(t);
      }
      setAvailableTags(Array.from(tagSet));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to load your feeds.');
    } finally {
      setLoading(false);
    }
  }, [api]);

  useEffect(() => {
    void loadWorkspace();
  }, [loadWorkspace]);

  // Load individual feed articles when viewing `/feeds/:subscriptionId`
  useEffect(() => {
    if (!subscriptionId) {
      setFeedDetail(null);
      return;
    }
    let active = true;
    setLoadingDetail(true);
    setError(null);
    api
      .listFeedSubscriptionArticles(subscriptionId, 50)
      .then((res) => {
        if (active) setFeedDetail(res);
      })
      .catch((err) => {
        if (active) {
          setFeedDetail(null);
          setError(err instanceof Error ? err.message : 'Unable to load articles for this feed.');
        }
      })
      .finally(() => {
        if (active) setLoadingDetail(false);
      });
    return () => {
      active = false;
    };
  }, [api, subscriptionId]);

  function switchTab(next: FeedsTab) {
    const params = new URLSearchParams(searchParams);
    if (next === 'inbox') {
      params.delete('tab');
    } else {
      params.set('tab', next);
    }
    setSearchParams(params, { replace: true });
  }

  // Group Inbox counts by source domain for the source filter dropdown
  const inboxCountByDomain = useMemo(() => {
    const map = new Map<string, number>();
    for (const item of inboxItems) {
      const domain = item.article.source_domain.replace(/^www\./i, '').toLowerCase();
      if (!domain) continue;
      map.set(domain, (map.get(domain) || 0) + 1);
    }
    return map;
  }, [inboxItems]);

  const visibleInboxItems = useMemo(() => {
    if (!selectedSourceDomain) return inboxItems;
    return inboxItems.filter(
      (i) => i.article.source_domain.replace(/^www\./i, '').toLowerCase() === selectedSourceDomain,
    );
  }, [inboxItems, selectedSourceDomain]);

  const filteredSubscriptions = useMemo(() => {
    const q = subFilterQuery.trim().toLowerCase();
    if (!q) return subscriptions;
    return subscriptions.filter(
      (sub) =>
        sub.title.toLowerCase().includes(q) ||
        sub.feed_url.toLowerCase().includes(q) ||
        (sub.site_url || '').toLowerCase().includes(q),
    );
  }, [subscriptions, subFilterQuery]);

  const activeSubscription = useMemo(
    () => subscriptions.find((s) => s.id === subscriptionId) || null,
    [subscriptions, subscriptionId],
  );

  async function handleSaveInboxToQueue(item: LibraryItem) {
    const previous = inboxItems;
    setInboxItems((prev) => prev.filter((i) => i.id !== item.id));
    try {
      await api.updateLibraryItem(item.id, { state: 'queue' });
      showToast('Moved to Queue', {
        actionLabel: 'Undo',
        onAction: async () => {
          try {
            await api.updateLibraryItem(item.id, { state: 'inbox' });
            setInboxItems(previous);
          } catch {
            // ignore
          }
        },
      });
    } catch {
      setInboxItems(previous);
      showToast('Could not move article to Queue');
    }
  }

  async function handleToggleArchive(item: LibraryItem) {
    const previous = inboxItems;
    setInboxItems((prev) => prev.filter((i) => i.id !== item.id));
    try {
      await api.updateLibraryItem(item.id, { state: 'archive' });
      showToast('Archived');
    } catch {
      setInboxItems(previous);
      showToast('Could not archive article');
    }
  }

  async function handleToggleFavorite(item: LibraryItem) {
    const nextFav = !item.is_favorite;
    const previous = inboxItems;
    setInboxItems((prev) =>
      prev.map((i) => (i.id === item.id ? { ...i, is_favorite: nextFav } : i)),
    );
    try {
      await api.updateLibraryItem(item.id, { is_favorite: nextFav });
      showToast(nextFav ? 'Added to Favorites' : 'Removed from Favorites');
    } catch {
      setInboxItems(previous);
      showToast('Could not update favorite');
    }
  }

  async function handleUpdateTags(item: LibraryItem, nextTags: string[]) {
    const previous = inboxItems;
    setInboxItems((prev) => prev.map((i) => (i.id === item.id ? { ...i, tags: nextTags } : i)));
    setAvailableTags((prev) => Array.from(new Set([...prev, ...nextTags])));
    try {
      const updated = await api.updateLibraryItem(item.id, { tags: nextTags });
      setInboxItems((prev) => prev.map((i) => (i.id === item.id ? updated : i)));
    } catch {
      setInboxItems(previous);
      showToast('Could not update tags');
    }
  }

  async function handleDelete(item: LibraryItem) {
    const previous = inboxItems;
    setInboxItems((prev) => prev.filter((i) => i.id !== item.id));
    try {
      await api.deleteLibraryItem(item.id);
      showToast('Removed from library');
    } catch {
      setInboxItems(previous);
      showToast('Could not remove item');
    }
  }

  async function handleUnsubscribe(sub: FeedSubscription, returnToList = false) {
    const previous = subscriptions;
    setUnsubscribingId(sub.id);
    setSubscriptions((prev) => prev.filter((s) => s.id !== sub.id));
    try {
      await api.unsubscribeFeed(sub.id);
      if (returnToList) {
        navigate('/feeds?tab=following');
      }
      showToast(`Unfollowed ${sub.title}`, {
        actionLabel: 'Undo',
        onAction: async () => {
          try {
            const restored = await api.subscribeFeed(sub.feed_url);
            setSubscriptions((cur) => [restored, ...cur.filter((s) => s.id !== restored.id)]);
          } catch {
            // ignore
          }
        },
      });
    } catch {
      setSubscriptions(previous);
      showToast('Could not unfollow feed');
    } finally {
      setUnsubscribingId(null);
    }
  }

  async function handleSaveFeedArticle(entry: FeedSubscriptionArticle) {
    setSavingArticleUrl(entry.article.canonical_url);
    try {
      const res = await api.importUrl({
        url: entry.article.canonical_url,
        saved_via: 'manual',
      });
      setFeedDetail((prev) => {
        if (!prev) return prev;
        return {
          ...prev,
          articles: prev.articles.map((a) =>
            a.article.id === entry.article.id
              ? {
                  ...a,
                  library_item_id: res.library_item.id,
                  state: res.library_item.state,
                  saved_at: res.library_item.saved_at,
                }
              : a,
          ),
        };
      });
      showToast(res.deduplicated ? 'Already in your library' : 'Saved to Queue');
    } catch {
      showToast('Could not save article');
    } finally {
      setSavingArticleUrl(null);
    }
  }

  // --- FEED DETAIL VIEW (`/feeds/:subscriptionId`) ---
  if (subscriptionId) {
    const detailTitle = feedDetail?.title || activeSubscription?.title || 'Feed';
    const detailDomain = extractHostname(
      activeSubscription?.site_url || feedDetail?.feed_url || activeSubscription?.feed_url,
    );
    const lastPolledLabel = formatRelativeTime(activeSubscription?.last_polled_at);
    const breadcrumbs: BreadcrumbItem[] = [
      { label: 'Feeds', to: '/feeds?tab=following' },
      { label: detailTitle },
    ];

    return (
      <AppShell breadcrumbs={breadcrumbs} onOpenSaveModal={() => setSaveModalOpen(true)}>
        {/* Feed Masthead */}
        <section
          data-testid="feed-detail-header"
          className="flex flex-wrap items-center justify-between gap-4 border-b border-[var(--border-hairline)] pb-5"
        >
          <div className="flex min-w-0 items-center gap-3.5">
            <span
              aria-hidden="true"
              className={[
                'flex h-11 w-11 shrink-0 items-center justify-center rounded-xl text-base font-semibold ring-1 ring-inset ring-black/6 dark:ring-white/10',
                getDomainMonogramStyle(detailDomain || detailTitle),
              ].join(' ')}
            >
              {getDomainMonogram(detailDomain, detailTitle)}
            </span>
            <div className="min-w-0">
              <h1 className="truncate font-editorial text-[24px] font-bold leading-[1.35] tracking-[-0.02em] text-[var(--text-primary)]">
                {detailTitle}
              </h1>
              <div className="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-[var(--text-muted)]">
                {detailDomain && (() => {
                  const safeSiteHref =
                    sanitizeHttpUrl(activeSubscription?.site_url) ||
                    sanitizeHttpUrl(`https://${detailDomain}`);
                  return safeSiteHref ? (
                    <a
                      href={safeSiteHref}
                      target="_blank"
                      rel="noopener noreferrer"
                      className="inline-flex items-center gap-1 font-medium text-[var(--accent-link)] hover:underline"
                    >
                      <span>{detailDomain}</span>
                      <ExternalLink className="h-3 w-3" />
                    </a>
                  ) : (
                    <span className="font-medium text-[var(--text-secondary)]">{detailDomain}</span>
                  );
                })()}
                {lastPolledLabel && (
                  <>
                    <span aria-hidden="true">·</span>
                    <span className="inline-flex items-center gap-1">
                      <Clock className="h-3 w-3" />
                      Updated {lastPolledLabel}
                    </span>
                  </>
                )}
              </div>
            </div>
          </div>

          {activeSubscription && (
            <button
              type="button"
              disabled={unsubscribingId === activeSubscription.id}
              onClick={() => void handleUnsubscribe(activeSubscription, true)}
              data-testid="feed-detail-unsubscribe-btn"
              className="inline-flex h-8 items-center gap-1.5 rounded-full border border-[var(--border-strong)] bg-[var(--bg-card)] px-3.5 text-xs font-semibold text-[var(--text-secondary)] transition-colors hover:border-[var(--status-danger-border)] hover:bg-[var(--status-danger-bg)] hover:text-[var(--status-danger-fg)] disabled:opacity-50"
            >
              <Trash2 className="h-3.5 w-3.5" />
              <span>Unfollow</span>
            </button>
          )}
        </section>

        {/* Feed Articles */}
        <section className="mt-6" aria-label="Feed articles">
          <div className="mb-2 flex items-center justify-between px-1">
            <h2 className="text-xs font-semibold uppercase tracking-[0.06em] text-[var(--text-faint)]">
              Recent Issues {!loadingDetail && feedDetail ? `(${feedDetail.articles.length})` : ''}
            </h2>
          </div>

          {loadingDetail ? (
            <div className="divide-y divide-[var(--border-hairline)] border-t border-[var(--border-hairline)]">
              {[0, 1, 2, 3].map((idx) => (
                <div key={idx} className="space-y-2 py-4">
                  <div className="h-3 w-36 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  <div className="h-5 w-3/4 animate-pulse rounded bg-[var(--bg-subtle)]" />
                </div>
              ))}
            </div>
          ) : error ? (
            <div className="rp-card px-6 py-12 text-center">
              <p className="text-sm font-semibold text-[var(--text-primary)]">{error}</p>
              <button
                type="button"
                onClick={() => navigate('/feeds?tab=following')}
                className="mt-4 rounded-full bg-[var(--accent-brand)] px-4 py-2 text-xs font-semibold text-[var(--accent-brand-fg)]"
              >
                Back to Following
              </button>
            </div>
          ) : !feedDetail || feedDetail.articles.length === 0 ? (
            <div className="rp-card px-6 py-14 text-center">
              <Rss className="mx-auto h-6 w-6 text-[var(--text-faint)]" />
              <p className="mt-3 font-editorial text-lg font-semibold text-[var(--text-primary)]">
                No issues indexed yet
              </p>
              <p className="mt-1 text-xs text-[var(--text-secondary)]">
                New posts from {detailTitle} will appear here automatically on the next sync.
              </p>
            </div>
          ) : (
            <div
              role="list"
              className="divide-y divide-[var(--border-hairline)] border-t border-[var(--border-hairline)]"
            >
              {feedDetail.articles.map((entry) => {
                const mins = estimateReadingMinutes(entry.article);
                const dateLabel =
                  formatPublishDate(entry.published_at || entry.article.published_at) ||
                  formatRelativeTime(entry.discovered_at);
                const saving = savingArticleUrl === entry.article.canonical_url;

                return (
                  <div key={entry.article.id} role="listitem">
                    <div
                      data-testid={`feed-article-${entry.article.id}`}
                      className="group -mx-2.5 flex items-center justify-between gap-4 rounded-lg px-2.5 py-4 transition-colors hover:bg-[var(--bg-hover)]"
                    >
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-[12px] text-[var(--text-muted)]">
                        {entry.article.authors[0] && (
                          <>
                            <span className="font-medium text-[var(--text-secondary)]">
                              {entry.article.authors[0]}
                            </span>
                            <span aria-hidden="true">·</span>
                          </>
                        )}
                        {dateLabel && (
                          <>
                            <span>{dateLabel}</span>
                            <span aria-hidden="true">·</span>
                          </>
                        )}
                        <span className="tabular-nums">{mins} min read</span>
                      </div>

                      {entry.library_item_id ? (
                        <Link
                          to={`/item/${entry.library_item_id}`}
                          className="mt-1 block text-[16px] font-semibold leading-[1.35] tracking-[-0.015em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)]"
                        >
                          {entry.article.title}
                        </Link>
                      ) : (() => {
                        const safeEntryHref = sanitizeHttpUrl(entry.article.canonical_url);
                        return safeEntryHref ? (
                          <a
                            href={safeEntryHref}
                            target="_blank"
                            rel="noopener noreferrer"
                            className="mt-1 inline-flex items-baseline gap-1.5 text-[16px] font-semibold leading-[1.35] tracking-[-0.015em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)]"
                          >
                            <span>{entry.article.title}</span>
                            <ArrowUpRight className="h-3.5 w-3.5 shrink-0 opacity-45" />
                          </a>
                        ) : (
                          <span className="mt-1 block text-[16px] font-semibold leading-[1.35] tracking-[-0.015em] text-[var(--text-primary)]">
                            {entry.article.title}
                          </span>
                        );
                      })()}
                    </div>

                    <div className="shrink-0">
                      {entry.library_item_id ? (
                        <Link
                          to={`/item/${entry.library_item_id}`}
                          className="inline-flex h-8 items-center gap-1.5 rounded-full bg-[var(--status-success-bg)] px-3 text-xs font-semibold text-[var(--status-success-fg)] transition-opacity hover:opacity-85"
                        >
                          <BookmarkCheck className="h-3.5 w-3.5" />
                          <span>
                            {entry.is_completed
                              ? 'Read'
                              : entry.state === 'queue'
                                ? 'In Queue'
                                : 'Open'}
                          </span>
                        </Link>
                      ) : (
                        <button
                          type="button"
                          disabled={saving}
                          onClick={() => void handleSaveFeedArticle(entry)}
                          className="inline-flex h-8 items-center gap-1.5 rounded-full border border-[var(--border-strong)] bg-[var(--bg-card)] px-3 text-xs font-semibold text-[var(--text-primary)] transition-colors hover:border-[var(--accent-brand)] hover:bg-[var(--accent-brand)] hover:text-[var(--accent-brand-fg)] disabled:opacity-50"
                        >
                          {saving ? (
                            <Loader2 className="h-3.5 w-3.5 animate-spin" />
                          ) : (
                            <BookmarkPlus className="h-3.5 w-3.5" />
                          )}
                          <span>Save to Queue</span>
                        </button>
                      )}
                    </div>
                  </div>
                  </div>
                );
              })}
            </div>
          )}
        </section>

        <SaveUrlModal
          open={saveModalOpen}
          onClose={() => setSaveModalOpen(false)}
          onSaved={(_saved, dedup) =>
            showToast(dedup ? 'Already in your library' : 'Saved to Queue')
          }
        />
      </AppShell>
    );
  }

  // --- MAIN FEEDS PAGE (`/feeds`) ---
  const nearLimit =
    typeof subscriptionLimit === 'number' &&
    subscriptionLimit > 0 &&
    subscriptions.length >= Math.max(1, subscriptionLimit - 2);

  const feedsTopbar = (
    <>
      {/* Static Page Title + Separator + Crisp shadcn/ui Segmented Tabs */}
      <div className="flex min-w-0 items-center gap-2.5 sm:gap-3">
        <div className="hidden shrink-0 items-center gap-2 sm:flex">
          <Rss aria-hidden="true" className="h-4 w-4 shrink-0 text-[var(--text-secondary)]" />
          <h1 className="whitespace-nowrap text-[15px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
            Feeds
          </h1>
        </div>
        <span
          aria-hidden="true"
          className="hidden h-4 w-px shrink-0 bg-[var(--border-hairline)] sm:block"
        />
        <SegmentedTabs<FeedsTab>
          ariaLabel="Feeds sections"
          data-testid="feeds-tab-picker"
          size="sm"
          value={activeTab}
          onChange={switchTab}
          items={[
            {
              id: 'inbox',
              label: 'Inbox',
              count: !loading ? inboxItems.length : undefined,
              icon: Inbox,
              testId: 'feeds-tab-inbox',
            },
            {
              id: 'following',
              label: 'Following',
              count: !loading ? subscriptions.length : undefined,
              icon: Rss,
              testId: 'feeds-tab-following',
            },
          ]}
        />
      </div>

      {/* Right Controls: Crisp shadcn/ui outline triggers & recessed density switcher */}
      <div className="flex shrink-0 items-center gap-1.5">
        {activeTab === 'inbox' && !loading && subscriptions.length > 0 && (
          <div className="relative inline-flex h-[30px] items-center gap-1 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-2 text-[11.5px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] sm:px-2.5 sm:text-[12px]">
            <span className="pointer-events-none max-w-[92px] truncate select-none sm:max-w-[140px]">
              {selectedSourceDomain
                ? subscriptions.find(
                    (s) => extractHostname(s.site_url || s.feed_url) === selectedSourceDomain,
                  )?.title || selectedSourceDomain
                : 'All sources'}
            </span>
            <ChevronRight className="pointer-events-none h-3 w-3 rotate-90 text-[var(--text-muted)]" />
            <select
              aria-label="Filter inbox by subscription"
              value={selectedSourceDomain ?? ''}
              onChange={(e) => setSelectedSourceDomain(e.target.value || null)}
              className="absolute inset-0 h-full w-full cursor-pointer opacity-0"
            >
              <option value="">All sources ({inboxItems.length})</option>
              {subscriptions.map((sub) => {
                const domain = extractHostname(sub.site_url || sub.feed_url);
                if (!domain) return null;
                const count = inboxCountByDomain.get(domain) || 0;
                return (
                  <option key={sub.id} value={domain}>
                    {sub.title}
                    {count > 0 ? ` (${count})` : ''}
                  </option>
                );
              })}
            </select>
          </div>
        )}

        {activeTab === 'inbox' && (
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
              data-testid="feeds-density-compact"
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
              data-testid="feeds-density-summary"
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
        )}

        <button
          type="button"
          onClick={() => setAddFeedOpen(true)}
          data-testid="feeds-add-btn"
          className="inline-flex h-[30px] items-center gap-1 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-2 text-[11.5px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] sm:gap-1.5 sm:px-2.5 sm:text-[12px]"
        >
          <Plus className="h-3.5 w-3.5" />
          <span>
            Add<span className="hidden sm:inline"> feed</span>
          </span>
        </button>
      </div>
    </>
  );

  return (
    <AppShell
      header={feedsTopbar}
      onOpenSaveModal={() => setSaveModalOpen(true)}
    >
      {/* INBOX TAB: Centered Matter-style editorial stream (zero pill bar clutter) */}
      {activeTab === 'inbox' ? (
        <div>
          {loading ? (
            <div className="divide-y divide-[var(--border-hairline)]">
              {[0, 1, 2, 3].map((row) => (
                <div key={row} className="space-y-2.5 py-4">
                  <div className="h-3.5 w-2/3 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  <div className="h-3 w-44 animate-pulse rounded bg-[var(--bg-subtle)]" />
                </div>
              ))}
            </div>
          ) : error ? (
            <div className="py-14 text-center">
              <p className="text-sm font-semibold text-[var(--text-primary)]">{error}</p>
              <button
                type="button"
                onClick={() => void loadWorkspace()}
                className="mt-4 inline-flex items-center gap-1.5 rounded-lg border border-[var(--border-strong)] px-4 py-2 text-xs font-medium text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
              >
                <RefreshCw className="h-3.5 w-3.5" />
                Retry
              </button>
            </div>
          ) : visibleInboxItems.length === 0 ? (
            <div
              data-testid="feeds-inbox-empty"
              className="px-4 py-20 text-center"
            >
              <div className="mx-auto mb-4 flex h-10 w-10 items-center justify-center rounded-xl bg-[var(--bg-subtle)] text-[var(--text-secondary)]">
                {subscriptions.length > 0 ? (
                  <Inbox className="h-5 w-5" />
                ) : (
                  <Rss className="h-5 w-5" />
                )}
              </div>
              <h2 className="text-[17px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
                {selectedSourceDomain
                  ? `No unread posts from ${selectedSourceDomain}`
                  : subscriptions.length > 0
                    ? 'Your feed inbox is clear'
                    : 'Follow your favorite blogs & newsletters'}
              </h2>
              <p className="mx-auto mt-1.5 max-w-sm text-[13px] leading-relaxed text-[var(--text-muted)]">
                {selectedSourceDomain
                  ? 'Clear the source filter or open this publication in Following to browse its recent archive.'
                  : subscriptions.length > 0
                    ? 'New writing from your followed publications lands here for calm triage before moving to Queue.'
                    : 'Follow favorite blogs, writers, and newsletters in one quiet inbox.'}
              </p>

              <div className="mt-5 flex flex-wrap items-center justify-center gap-2.5">
                {selectedSourceDomain ? (
                  <button
                    type="button"
                    onClick={() => setSelectedSourceDomain(null)}
                    className="rounded-lg border border-[var(--border-strong)] px-3.5 py-1.5 text-xs font-medium text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
                  >
                    Show all feeds
                  </button>
                ) : (
                  <>
                    <button
                      type="button"
                      onClick={() => setAddFeedOpen(true)}
                      className="inline-flex h-8 items-center gap-1.5 rounded-lg bg-[var(--accent-brand)] px-4 text-xs font-semibold text-[var(--accent-brand-fg)] hover:bg-[var(--accent-brand-hover)]"
                    >
                      <Plus className="h-3.5 w-3.5" />
                      Add feed
                    </button>
                    {subscriptions.length > 0 && (
                      <button
                        type="button"
                        onClick={() => switchTab('following')}
                        className="inline-flex h-8 items-center gap-1.5 rounded-lg border border-[var(--border-strong)] px-3.5 text-xs font-medium text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
                      >
                        Browse {subscriptions.length} following
                      </button>
                    )}
                  </>
                )}
              </div>
            </div>
          ) : (
            <div
              role="list"
              aria-label="Feeds inbox articles"
              className="divide-y divide-[var(--border-hairline)]"
            >
              {visibleInboxItems.map((item) => (
                <div role="listitem" key={item.id}>
                  <ArticleRow
                    item={item}
                    highlightCount={highlightCounts[item.id] || 0}
                    density={density}
                    availableTags={availableTags}
                    onSaveToQueue={(it) => void handleSaveInboxToQueue(it)}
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
      ) : (
        /* FOLLOWING TAB: Open borderless hairline subscriptions directory */
        <div data-testid="feeds-following-view" className="space-y-3">
          {/* Quiet Search & Inline Quota Line */}
          <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--border-hairline)] pb-3">
            <div className="relative flex-1 sm:max-w-xs">
              <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--text-faint)]" />
              <input
                type="search"
                value={subFilterQuery}
                onChange={(e) => setSubFilterQuery(e.target.value)}
                placeholder="Filter subscriptions…"
                aria-label="Filter subscriptions"
                data-testid="feeds-following-search"
                className="h-8 w-full rounded-md border border-[var(--border-hairline)] bg-transparent pl-8 pr-3 text-[12.5px] text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:border-[var(--border-strong)] focus:outline-none"
              />
            </div>

            {typeof subscriptionLimit === 'number' && (
              <div
                data-testid="feeds-quota-pill"
                className="inline-flex items-center gap-2 text-[12px] text-[var(--text-muted)]"
              >
                <span className="tabular-nums">
                  {subscriptions.length} / {subscriptionLimit} feeds
                </span>
                {nearLimit && isBillingOriginAvailable() && (
                  <Link
                    to="/membership"
                    className="inline-flex items-center gap-1 font-medium text-[var(--text-primary)] hover:underline"
                  >
                    <Sparkles className="h-3 w-3" />
                    Upgrade
                  </Link>
                )}
              </div>
            )}
          </div>

          {loading ? (
            <div className="divide-y divide-[var(--border-hairline)]">
              {[0, 1, 2].map((idx) => (
                <div key={idx} className="flex items-center gap-3 py-3.5">
                  <div className="h-8 w-8 animate-pulse rounded-lg bg-[var(--bg-subtle)]" />
                  <div className="flex-1 space-y-2">
                    <div className="h-4 w-44 animate-pulse rounded bg-[var(--bg-subtle)]" />
                    <div className="h-3 w-64 animate-pulse rounded bg-[var(--bg-subtle)]" />
                  </div>
                </div>
              ))}
            </div>
          ) : filteredSubscriptions.length === 0 ? (
            <div className="px-4 py-16 text-center">
              <h2 className="text-[16px] font-semibold text-[var(--text-primary)]">
                {subFilterQuery.trim() ? 'No matching subscriptions' : 'No feeds followed yet'}
              </h2>
              <p className="mx-auto mt-1.5 max-w-sm text-[13px] text-[var(--text-muted)]">
                {subFilterQuery.trim()
                  ? 'Try another search term or add a new publication.'
                  : 'Follow independent writers, publications, and newsletters to read them here.'}
              </p>
              <button
                type="button"
                onClick={() => setAddFeedOpen(true)}
                className="mt-4 inline-flex h-8 items-center gap-1.5 rounded-lg border border-[var(--border-strong)] px-3.5 text-xs font-medium text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
              >
                <Plus className="h-3.5 w-3.5" />
                Add feed
              </button>
            </div>
          ) : (
            <div
              role="list"
              aria-label="Followed feeds"
              className="divide-y divide-[var(--border-hairline)]"
            >
              {filteredSubscriptions.map((sub) => {
                const domain = extractHostname(sub.site_url || sub.feed_url);
                const lastPolled = formatRelativeTime(sub.last_polled_at);
                const hasError =
                  sub.status === 'error' || (sub.consecutive_failures ?? 0) > 0;
                const inboxCount = domain ? inboxCountByDomain.get(domain) || 0 : 0;

                return (
                  <div key={sub.id} role="listitem">
                    <div
                      data-testid={`subscription-row-${sub.id}`}
                      className="group -mx-2.5 flex items-center justify-between gap-3 rounded-lg px-2.5 py-3 transition-colors hover:bg-[var(--bg-hover)]"
                    >
                    <Link
                      to={`/feeds/${sub.id}`}
                      className="flex min-w-0 flex-1 items-center gap-3.5 focus:outline-none"
                    >
                      <span
                        aria-hidden="true"
                        className={[
                          'flex h-[34px] w-[34px] shrink-0 items-center justify-center rounded-lg text-[13px] font-semibold',
                          getDomainMonogramStyle(domain || sub.title),
                        ].join(' ')}
                      >
                        {getDomainMonogram(domain, sub.title)}
                      </span>

                      <div className="min-w-0 flex-1">
                        <div className="flex items-center gap-2">
                          <span className="truncate text-[14px] font-semibold tracking-[-0.01em] text-[var(--text-primary)]">
                            {sub.title}
                          </span>
                          {inboxCount > 0 && (
                            <span className="shrink-0 rounded-[5px] bg-[var(--bg-subtle)] px-1.5 py-0.5 text-[11px] font-medium tabular-nums text-[var(--text-secondary)]">
                              {inboxCount} new
                            </span>
                          )}
                        </div>

                        <div className="mt-0.5 flex flex-wrap items-center gap-x-1.5 text-[12px] text-[var(--text-muted)]">
                          <span className="truncate">{domain || sub.feed_url}</span>
                          {hasError ? (
                            <>
                              <span aria-hidden="true">·</span>
                              <span className="inline-flex items-center gap-1 text-[var(--status-danger-fg)]">
                                <AlertTriangle className="h-3 w-3" />
                                Couldn’t refresh
                              </span>
                            </>
                          ) : (
                            lastPolled && (
                              <>
                                <span aria-hidden="true">·</span>
                                <span className="text-[var(--text-faint)]">
                                  Updated {lastPolled}
                                </span>
                              </>
                            )
                          )}
                        </div>
                      </div>
                    </Link>

                    <div className="flex shrink-0 items-center gap-1">
                      <button
                        type="button"
                        disabled={unsubscribingId === sub.id}
                        onClick={() => void handleUnsubscribe(sub)}
                        aria-label={`Unfollow ${sub.title}`}
                        data-testid={`unsubscribe-btn-${sub.id}`}
                        className="rounded-md px-2 py-1 text-[12px] font-medium text-[var(--text-muted)] opacity-0 transition-all hover:bg-[var(--status-danger-bg)] hover:text-[var(--status-danger-fg)] group-hover:opacity-100 group-focus-within:opacity-100 focus-visible:opacity-100"
                      >
                        Unfollow
                      </button>

                      <Link
                        to={`/feeds/${sub.id}`}
                        aria-label={`Browse articles from ${sub.title}`}
                        className="flex h-7 w-7 items-center justify-center rounded-md text-[var(--text-faint)] transition-colors hover:text-[var(--text-primary)]"
                      >
                        <ChevronRight className="h-4 w-4" />
                      </Link>
                    </div>
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      )}

      <AddFeedModal
        open={addFeedOpen}
        existingSubscriptions={subscriptions}
        subscriptionLimit={subscriptionLimit}
        onClose={() => setAddFeedOpen(false)}
        onSubscribed={(sub) => {
          setSubscriptions((prev) => [sub, ...prev.filter((s) => s.id !== sub.id)]);
        }}
      />

      <SaveUrlModal
        open={saveModalOpen}
        onClose={() => setSaveModalOpen(false)}
        onSaved={(_saved, dedup) =>
          showToast(dedup ? 'Already in your library' : 'Saved to Queue')
        }
      />
    </AppShell>
  );
}
