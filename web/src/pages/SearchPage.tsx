import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import {
  Archive,
  ArrowUpDown,
  BookOpen,
  ChevronDown,
  ChevronRight,
  ChevronUp,
  Clock,
  FileText,
  Headphones,
  Highlighter,
  Library,
  Loader2,
  Mail,
  MoreHorizontal,
  PlaySquare,
  Search,
  Star,
  StickyNote,
  X,
} from 'lucide-react';
import { AppShell } from '../components/AppShell';
import { ArticleRow } from '../components/ArticleRow';
import { SegmentedTabs } from '../components/SegmentedTabs';
import { useApi } from '../lib/useApi';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { getTagTone } from '../lib/tagColors';
import { useToast } from '../lib/toast';
import type {
  LibraryItem,
  LibraryState,
  NotebookEntry,
  SyncSearchHit,
  SyncSearchScope,
} from '../types/api';

type SearchStateFilter = 'all' | LibraryState;
type TagSortOrder = 'recent' | 'count' | 'alpha';

interface SourceDirectoryEntry {
  domain: string;
  count: number;
}

interface TagDirectoryEntry {
  tag: string;
  count: number;
  latestSavedAt: number;
}

const RECENT_SEARCHES_KEY = 'readerpod.search.recent';
const MAX_RECENT_SEARCHES = 5;

const FORMAT_BUCKETS = [
  { key: 'articles', title: 'Articles', icon: FileText },
  { key: 'newsletters', title: 'Newsletters', icon: Mail },
  { key: 'pdfs', title: 'PDFs', icon: FileText },
  { key: 'youtube', title: 'YouTube', icon: PlaySquare },
  { key: 'podcasts', title: 'Podcasts', icon: Headphones },
] as const;

const CONTENT_SCOPE_CHIPS: Array<{ id: SyncSearchScope; label: string }> = [
  { id: 'all', label: 'All' },
  { id: 'articles', label: 'Articles' },
  { id: 'highlights', label: 'Highlights' },
  { id: 'notes', label: 'Notes' },
];

const STATE_FILTER_TABS: Array<{ id: SearchStateFilter; label: string }> = [
  { id: 'all', label: 'All Library' },
  { id: 'queue', label: 'Queue' },
  { id: 'inbox', label: 'Feeds' },
  { id: 'archive', label: 'Archive' },
];

function countFormat(items: LibraryItem[], bucket: string): number {
  return items.filter((item) => {
    const st = item.article.source_type;
    if (bucket === 'articles') {
      return st === 'web' || st === 'x_post' || st === 'x_article' || st === 'wechat' || st === 'epub';
    }
    if (bucket === 'newsletters') return item.saved_via === 'newsletter_forwarding';
    if (bucket === 'pdfs') return st === 'pdf';
    if (bucket === 'youtube') return st === 'youtube';
    if (bucket === 'podcasts') return st === 'podcast';
    return false;
  }).length;
}

function loadRecentSearches(): string[] {
  if (typeof window === 'undefined') return [];
  try {
    const raw = localStorage.getItem(RECENT_SEARCHES_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed)
      ? parsed.filter((v): v is string => typeof v === 'string' && v.trim().length > 0).slice(0, MAX_RECENT_SEARCHES)
      : [];
  } catch {
    return [];
  }
}

function saveRecentSearches(queries: string[]): void {
  try {
    localStorage.setItem(RECENT_SEARCHES_KEY, JSON.stringify(queries.slice(0, MAX_RECENT_SEARCHES)));
  } catch {
    // ignore storage failures
  }
}

function renderHighlightedText(text: string, query: string): React.ReactNode {
  const cleaned = query.trim();
  if (!cleaned || !text) return text;
  const tokens = cleaned
    .split(/\s+/)
    .map((t) => t.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))
    .filter((t) => t.length >= 2);
  if (tokens.length === 0) return text;
  const regex = new RegExp(`(${tokens.join('|')})`, 'gi');
  const parts = text.split(regex);
  return parts.map((part, idx) =>
    idx % 2 === 1 ? (
      <mark
        key={idx}
        className="rounded-[2px] bg-black/[0.09] font-semibold text-[var(--text-primary)] dark:bg-white/[0.18]"
      >
        {part}
      </mark>
    ) : (
      <React.Fragment key={idx}>{part}</React.Fragment>
    ),
  );
}

function formatStateLabel(state: LibraryState): string {
  if (state === 'inbox') return 'Feeds';
  if (state === 'archive') return 'Archive';
  return 'Queue';
}

function HitTypeBadge({ hitType }: { hitType: SyncSearchHit['hit_type'] }) {
  const config =
    hitType === 'highlight'
      ? {
          label: 'Highlight',
          icon: Highlighter,
          cls: 'bg-[var(--badge-hl-bg)] text-[var(--badge-hl-fg)]',
        }
      : hitType === 'note'
        ? {
            label: 'Note',
            icon: StickyNote,
            cls: 'bg-[var(--accent-brand-soft)] text-[var(--accent-link)]',
          }
        : hitType === 'transcript'
          ? {
              label: 'Transcript',
              icon: Headphones,
              cls: 'bg-[var(--bg-subtle)] text-[var(--text-secondary)]',
            }
          : {
              label: 'Article',
              icon: BookOpen,
              cls: 'bg-[var(--bg-subtle)] text-[var(--text-secondary)]',
            };
  const Icon = config.icon;
  return (
    <span
      className={`inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10.5px] font-semibold ${config.cls}`}
    >
      <Icon className="h-2.5 w-2.5" aria-hidden="true" />
      <span>{config.label}</span>
    </span>
  );
}

/**
 * ReaderPod Full-Text Search & Library Directory:
 * - Real server-backed full-text search (`GET /v1/sync/search`) across article bodies,
 *   highlights, and notes with scope + state facets and highlighted match snippets,
 *   plus automatic offline/mock client-side fallback.
 * - Empty query shows recent searches + grouped Library Directory (Collections, Sources,
 *   Formats, and Linear-inspired colored-dot Tags).
 */
export function SearchPage() {
  const api = useApi();
  const navigate = useNavigate();
  const location = useLocation();
  const { showToast } = useToast();
  const searchInputRef = useRef<HTMLInputElement>(null);
  const searchSeqRef = useRef(0);

  const [query, setQuery] = useState('');
  const [stateFilter, setStateFilter] = useState<SearchStateFilter>('all');
  const [contentScope, setContentScope] = useState<SyncSearchScope>('all');
  const [recentSearches, setRecentSearches] = useState<string[]>(() => loadRecentSearches());

  const [allItems, setAllItems] = useState<LibraryItem[]>([]);
  const [allHighlights, setAllHighlights] = useState<NotebookEntry[]>([]);
  const [serverTagCounts, setServerTagCounts] = useState<Record<string, number> | null>(null);
  const [loading, setLoading] = useState(true);

  // Full-text backend search state
  const [serverHits, setServerHits] = useState<SyncSearchHit[] | null>(null);
  const [searchingServer, setSearchingServer] = useState(false);

  const [showsSources, setShowsSources] = useState(true);
  const [showsFormats, setShowsFormats] = useState(true);
  const [showsTags, setShowsTags] = useState(true);
  const [showAllSources, setShowAllSources] = useState(false);
  const [tagSort, setTagSort] = useState<TagSortOrder>('recent');

  useEffect(() => {
    let active = true;
    setLoading(true);
    Promise.all([
      api.listLibraryItems({ limit: 100 }).catch(() => ({ items: [] })),
      api.listAllNotebookAnnotations().catch(() => ({ items: [] })),
      api.listTags().catch(() => null),
    ])
      .then(([libRes, nbRes, tagsRes]) => {
        if (!active) return;
        setAllItems(libRes.items || []);
        setAllHighlights(nbRes.items || []);
        if (tagsRes && Array.isArray(tagsRes.tags)) {
          const map: Record<string, number> = {};
          for (const t of tagsRes.tags) map[t.name.toLowerCase()] = t.count;
          setServerTagCounts(map);
        } else {
          setServerTagCounts(null);
        }
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [api]);

  const trimmedQuery = query.trim();
  const normalizedQuery = trimmedQuery.toLowerCase();

  // Debounced server full-text search via `GET /v1/sync/search` with transparent fallback
  useEffect(() => {
    if (!trimmedQuery) {
      setServerHits(null);
      setSearchingServer(false);
      return;
    }

    const seq = ++searchSeqRef.current;
    setSearchingServer(true);

    const timer = window.setTimeout(() => {
      api
        .searchLibrary({
          q: trimmedQuery,
          scope: contentScope,
          state: stateFilter === 'all' ? undefined : stateFilter,
          limit: 30,
        })
        .then((res) => {
          if (searchSeqRef.current !== seq) return;
          if (res && Array.isArray(res.hits)) {
            setServerHits(res.hits);
          } else {
            setServerHits(null);
          }
        })
        .catch(() => {
          if (searchSeqRef.current !== seq) return;
          // Graceful fallback to local instant filtering when `/v1/sync/search` is unreachable
          setServerHits(null);
        })
        .finally(() => {
          if (searchSeqRef.current === seq) {
            setSearchingServer(false);
          }
        });
    }, 180);

    return () => {
      window.clearTimeout(timer);
    };
  }, [api, trimmedQuery, contentScope, stateFilter]);

  function commitRecentSearch(raw: string) {
    const clean = raw.trim();
    if (clean.length < 2) return;
    setRecentSearches((prev) => {
      const next = [clean, ...prev.filter((q) => q.toLowerCase() !== clean.toLowerCase())].slice(
        0,
        MAX_RECENT_SEARCHES,
      );
      saveRecentSearches(next);
      return next;
    });
  }

  function removeRecentSearch(target: string) {
    setRecentSearches((prev) => {
      const next = prev.filter((q) => q !== target);
      saveRecentSearches(next);
      return next;
    });
  }

  const itemById = useMemo(() => {
    const map = new Map<string, LibraryItem>();
    for (const item of allItems) map.set(item.id, item);
    return map;
  }, [allItems]);

  const highlightCountByItem = useMemo(() => {
    const map: Record<string, number> = {};
    for (const entry of allHighlights) {
      const lid = entry.annotation.library_item_id;
      map[lid] = (map[lid] || 0) + 1;
    }
    return map;
  }, [allHighlights]);

  const collectionCounts = useMemo(() => {
    const favorites = allItems.filter((i) => i.is_favorite).length;
    const archive = allItems.filter((i) => i.state === 'archive').length;
    const noteOnlyCount = allItems.filter(
      (i) => i.note.trim().length > 0 && !highlightCountByItem[i.id],
    ).length;
    return {
      all: allItems.length,
      favorites,
      highlights: allHighlights.length + noteOnlyCount,
      archive,
    };
  }, [allItems, allHighlights, highlightCountByItem]);

  const sources = useMemo<SourceDirectoryEntry[]>(() => {
    const map = new Map<string, number>();
    for (const item of allItems) {
      const domain = item.article.source_domain.replace(/^www\./, '').toLowerCase();
      if (!domain) continue;
      map.set(domain, (map.get(domain) || 0) + 1);
    }
    return Array.from(map.entries())
      .map(([domain, count]) => ({ domain, count }))
      .sort((a, b) => b.count - a.count || a.domain.localeCompare(b.domain));
  }, [allItems]);

  const sortedTags = useMemo<TagDirectoryEntry[]>(() => {
    const counts = new Map<string, number>();
    const latest = new Map<string, number>();

    for (const item of allItems) {
      const savedTs = Date.parse(item.saved_at) || 0;
      const seen = new Set<string>();
      for (const raw of item.tags || []) {
        const clean = raw.trim().toLowerCase();
        if (!clean || seen.has(clean)) continue;
        seen.add(clean);
        counts.set(clean, (counts.get(clean) || 0) + 1);
        latest.set(clean, Math.max(latest.get(clean) || 0, savedTs));
      }
    }

    if (serverTagCounts) {
      for (const [name, count] of Object.entries(serverTagCounts)) {
        counts.set(name, Math.max(counts.get(name) || 0, count));
      }
    }

    const list = Array.from(counts.entries()).map(([tag, count]) => ({
      tag,
      count,
      latestSavedAt: latest.get(tag) || 0,
    }));

    if (tagSort === 'recent') {
      list.sort((a, b) => b.latestSavedAt - a.latestSavedAt || a.tag.localeCompare(b.tag));
    } else if (tagSort === 'count') {
      list.sort((a, b) => b.count - a.count || a.tag.localeCompare(b.tag));
    } else {
      list.sort((a, b) => a.tag.localeCompare(b.tag));
    }
    return list;
  }, [allItems, serverTagCounts, tagSort]);

  const availableTags = useMemo(() => sortedTags.map((t) => t.tag), [sortedTags]);

  // Client-side fallback matches (used when server full-text search isn't available)
  const filteredItems = useMemo(() => {
    if (!normalizedQuery) return [];
    if (contentScope === 'highlights') return [];
    return allItems.filter((item) => {
      if (stateFilter !== 'all' && item.state !== stateFilter) return false;
      if (contentScope === 'notes') {
        return item.note.toLowerCase().includes(normalizedQuery);
      }
      return (
        item.article.title.toLowerCase().includes(normalizedQuery) ||
        item.article.source_domain.toLowerCase().includes(normalizedQuery) ||
        item.article.authors.some((a) => a.toLowerCase().includes(normalizedQuery)) ||
        item.tags.some((t) => t.toLowerCase().includes(normalizedQuery)) ||
        item.note.toLowerCase().includes(normalizedQuery)
      );
    });
  }, [allItems, stateFilter, contentScope, normalizedQuery]);

  const filteredHighlights = useMemo(() => {
    if (!normalizedQuery) return [];
    if (contentScope === 'articles') return [];
    const allowedItemIds =
      stateFilter !== 'all'
        ? new Set(allItems.filter((i) => i.state === stateFilter).map((i) => i.id))
        : null;
    return allHighlights.filter((entry) => {
      if (allowedItemIds && !allowedItemIds.has(entry.annotation.library_item_id)) return false;
      if (contentScope === 'notes') {
        return entry.annotation.note_body.toLowerCase().includes(normalizedQuery);
      }
      return (
        entry.article_title.toLowerCase().includes(normalizedQuery) ||
        entry.annotation.quoted_text.toLowerCase().includes(normalizedQuery) ||
        entry.annotation.note_body.toLowerCase().includes(normalizedQuery)
      );
    });
  }, [allHighlights, allItems, stateFilter, contentScope, normalizedQuery]);

  useEffect(() => {
    const state = location.state as { focusSearch?: boolean } | null;
    if (state?.focusSearch) {
      searchInputRef.current?.focus();
    }
  }, [location.state]);

  const queueUnreadCount = useMemo(() => {
    if (loading) return undefined;
    return allItems.filter(
      (i) => i.state === 'queue' && !i.is_completed && i.progress_ratio < 0.95,
    ).length;
  }, [allItems, loading]);

  const visibleSources = showAllSources ? sources : sources.slice(0, 4);

  const searchTopbar = (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        commitRecentSearch(query);
      }}
      className="flex w-full min-w-0 items-center gap-2.5"
    >
      <Search
        aria-hidden="true"
        className="h-4 w-4 shrink-0 text-[var(--text-muted)]"
      />
      <input
        ref={searchInputRef}
        type="search"
        value={query}
        onChange={(e) => setQuery(e.target.value)}
        placeholder="Search library…"
        aria-label="Search your library"
        data-testid="search-library-input"
        className="w-full min-w-0 border-none bg-transparent py-1 text-[15px] text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
      />
      {searchingServer && (
        <Loader2 className="h-3.5 w-3.5 shrink-0 animate-spin text-[var(--text-faint)]" />
      )}
      {query && (
        <button
          type="button"
          onClick={() => setQuery('')}
          aria-label="Clear search"
          className="flex h-7 w-7 shrink-0 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
        >
          <X className="h-4 w-4" />
        </button>
      )}
    </form>
  );

  return (
    <AppShell
      header={searchTopbar}
      queueUnreadCount={queueUnreadCount}
      notebookEntryCount={loading ? undefined : collectionCounts.highlights}
    >
      {/* Crisp shadcn/ui Segmented Filter Strip (shown when searching; recent terms when empty) */}
      {trimmedQuery ? (
        <div className="mb-4 flex flex-wrap items-center justify-between gap-2.5 border-b border-[var(--border-hairline)] pb-3">
          <SegmentedTabs<SyncSearchScope>
            ariaLabel="Filter results by content type"
            mode="group"
            size="sm"
            value={contentScope}
            onChange={setContentScope}
            items={CONTENT_SCOPE_CHIPS.map((chip) => ({
              id: chip.id,
              label: chip.label,
              testId: `search-facet-${chip.id}`,
            }))}
          />

          <SegmentedTabs<SearchStateFilter>
            ariaLabel="Search library state"
            data-testid="search-scope-picker"
            mode="tablist"
            size="sm"
            value={stateFilter}
            onChange={setStateFilter}
            items={STATE_FILTER_TABS.map((tab) => ({
              id: tab.id,
              label: tab.label,
              testId: `search-state-${tab.id}`,
            }))}
          />
        </div>
      ) : (
        recentSearches.length > 0 && (
          <div
            className="mb-5 flex flex-wrap items-center gap-2 border-b border-[var(--border-hairline)] pb-3"
            data-testid="recent-searches"
          >
            <span className="inline-flex items-center gap-1 text-[11.5px] text-[var(--text-faint)]">
              <Clock className="h-3 w-3" />
              Recent
            </span>
            {recentSearches.map((term) => (
              <span
                key={term}
                className="inline-flex items-center gap-1 rounded-[5px] bg-[var(--bg-subtle)] pl-2 pr-1 py-0.5 text-[12px] text-[var(--text-secondary)]"
              >
                <button
                  type="button"
                  onClick={() => setQuery(term)}
                  className="hover:text-[var(--text-primary)]"
                >
                  {term}
                </button>
                <button
                  type="button"
                  onClick={() => removeRecentSearch(term)}
                  aria-label={`Remove recent search ${term}`}
                  className="rounded p-0.5 text-[var(--text-faint)] hover:text-[var(--text-primary)]"
                >
                  <X className="h-2.5 w-2.5" />
                </button>
              </span>
            ))}
          </div>
        )
      )}

      {/* Empty Query -> Open Borderless Matter-Style Library Directory */}
      {!trimmedQuery ? (
        <div className="space-y-8" data-testid="search-library-directory">
          {/* 1. Collections */}
          <section aria-label="Collections">
            <div className="divide-y divide-[var(--border-hairline)]">
              {[
                {
                  to: '/all',
                  label: 'All Library',
                  count: collectionCounts.all,
                  icon: Library,
                },
                {
                  to: '/favorites',
                  label: 'Favorites',
                  count: collectionCounts.favorites,
                  icon: Star,
                },
                {
                  to: '/highlights',
                  label: 'Highlights',
                  count: collectionCounts.highlights,
                  icon: Highlighter,
                },
                {
                  to: '/archive',
                  label: 'Archive',
                  count: collectionCounts.archive,
                  icon: Archive,
                },
              ].map(({ to, label, count, icon: Icon }) => (
                <div key={to}>
                  <Link
                    to={to}
                    data-testid={`directory-collection-${label.toLowerCase().replace(/\s+/g, '-')}`}
                    className="-mx-2.5 flex items-center justify-between rounded-lg px-2.5 py-2.5 transition-colors hover:bg-[var(--bg-hover)]"
                  >
                    <span className="flex items-center gap-3">
                      <Icon className="h-4 w-4 shrink-0 text-[var(--text-muted)]" />
                      <span className="text-[14px] font-medium text-[var(--text-primary)]">
                        {label}
                      </span>
                    </span>
                    <span className="flex items-center gap-2 text-[12.5px] tabular-nums text-[var(--text-faint)]">
                      <span>{loading ? '–' : count}</span>
                      <ChevronRight className="h-3.5 w-3.5" />
                    </span>
                  </Link>
                </div>
              ))}
            </div>
          </section>

          {/* 2. Sources (Collapsible, Borderless) */}
          <section aria-label="Sources">
            <button
              type="button"
              onClick={() => setShowsSources((v) => !v)}
              aria-expanded={showsSources}
              data-testid="directory-section-sources"
              className="mb-1.5 flex w-full items-center justify-between py-1 text-[12px] font-medium text-[var(--text-faint)]"
            >
              <span>Sources</span>
              {showsSources ? (
                <ChevronDown className="h-3.5 w-3.5" />
              ) : (
                <ChevronRight className="h-3.5 w-3.5" />
              )}
            </button>

            {showsSources && (
              <div className="divide-y divide-[var(--border-hairline)]">
                {sources.length === 0 ? (
                  <p className="py-3 text-[13px] text-[var(--text-muted)]">
                    Sources will appear here when you save articles.
                  </p>
                ) : (
                  <>
                    {visibleSources.map((src) => (
                      <div key={src.domain}>
                        <Link
                          to={`/source/${encodeURIComponent(src.domain)}`}
                          data-testid={`directory-source-${src.domain}`}
                          className="-mx-2.5 flex items-center justify-between rounded-lg px-2.5 py-2.5 transition-colors hover:bg-[var(--bg-hover)]"
                        >
                          <span className="flex min-w-0 items-center gap-3">
                            <span
                              aria-hidden="true"
                              className={[
                                'flex h-6 w-6 shrink-0 items-center justify-center rounded-md text-[11px] font-semibold',
                                getDomainMonogramStyle(src.domain),
                              ].join(' ')}
                            >
                              {getDomainMonogram(src.domain)}
                            </span>
                            <span className="truncate text-[14px] text-[var(--text-primary)]">
                              {src.domain}
                            </span>
                          </span>
                          <span className="flex items-center gap-2 text-[12.5px] tabular-nums text-[var(--text-faint)]">
                            <span>{src.count}</span>
                            <ChevronRight className="h-3.5 w-3.5" />
                          </span>
                        </Link>
                      </div>
                    ))}
                    {sources.length > 4 && (
                      <div>
                        <button
                          type="button"
                          onClick={() => setShowAllSources((v) => !v)}
                          data-testid="directory-sources-toggle"
                          className="-mx-2.5 flex w-full items-center gap-2.5 rounded-lg px-2.5 py-2.5 text-left text-[13px] font-medium text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                        >
                          {showAllSources ? (
                            <ChevronUp className="h-3.5 w-3.5" />
                          ) : (
                            <MoreHorizontal className="h-3.5 w-3.5" />
                          )}
                          <span>{showAllSources ? 'Show Less' : 'Show All Sources'}</span>
                        </button>
                      </div>
                    )}
                  </>
                )}
              </div>
            )}
          </section>

          {/* 3. Formats (Collapsible, Borderless) */}
          <section aria-label="Formats">
            <button
              type="button"
              onClick={() => setShowsFormats((v) => !v)}
              aria-expanded={showsFormats}
              data-testid="directory-section-formats"
              className="mb-1.5 flex w-full items-center justify-between py-1 text-[12px] font-medium text-[var(--text-faint)]"
            >
              <span>Formats</span>
              {showsFormats ? (
                <ChevronDown className="h-3.5 w-3.5" />
              ) : (
                <ChevronRight className="h-3.5 w-3.5" />
              )}
            </button>

            {showsFormats && (
              <div className="divide-y divide-[var(--border-hairline)]">
                {FORMAT_BUCKETS.map(({ key, title, icon: Icon }) => (
                  <div key={key}>
                    <Link
                      to={`/format/${key}`}
                      data-testid={`directory-format-${key}`}
                      className="-mx-2.5 flex items-center justify-between rounded-lg px-2.5 py-2.5 transition-colors hover:bg-[var(--bg-hover)]"
                    >
                      <span className="flex items-center gap-3">
                        <Icon className="h-4 w-4 shrink-0 text-[var(--text-muted)]" />
                        <span className="text-[14px] text-[var(--text-primary)]">{title}</span>
                      </span>
                      <span className="flex items-center gap-2 text-[12.5px] tabular-nums text-[var(--text-faint)]">
                        <span>{countFormat(allItems, key)}</span>
                        <ChevronRight className="h-3.5 w-3.5" />
                      </span>
                    </Link>
                  </div>
                ))}
              </div>
            )}
          </section>

          {/* 4. Tags (Matter-style pure clean list) */}
          <section aria-label="Tags">
            <div className="mb-1.5 flex items-center justify-between gap-2">
              <button
                type="button"
                onClick={() => setShowsTags((v) => !v)}
                aria-expanded={showsTags}
                data-testid="directory-section-tags"
                className="flex flex-1 items-center justify-between py-1 text-[12px] font-medium text-[var(--text-faint)]"
              >
                <span>Tags</span>
                {showsTags ? (
                  <ChevronDown className="h-3.5 w-3.5" />
                ) : (
                  <ChevronRight className="h-3.5 w-3.5" />
                )}
              </button>

              {showsTags && sortedTags.length > 0 && (
                <div className="relative inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11.5px] text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]">
                  <ArrowUpDown className="pointer-events-none h-3 w-3" />
                  <span className="pointer-events-none select-none">
                    {tagSort === 'recent' ? 'Recent' : tagSort === 'count' ? 'Most Saved' : 'A–Z'}
                  </span>
                  <select
                    aria-label="Sort tags"
                    value={tagSort}
                    onChange={(e) => setTagSort(e.target.value as TagSortOrder)}
                    data-testid="directory-tags-sort"
                    className="absolute inset-0 h-full w-full cursor-pointer opacity-0"
                  >
                    <option value="recent">Recently Used</option>
                    <option value="count">Most Saved</option>
                    <option value="alpha">A–Z</option>
                  </select>
                </div>
              )}
            </div>

            {showsTags && (
              <div className="divide-y divide-[var(--border-hairline)]">
                {sortedTags.length === 0 ? (
                  <p className="py-3 text-[13px] text-[var(--text-muted)]">
                    Tags you add to saved items will appear here.
                  </p>
                ) : (
                  sortedTags.map((entry) => {
                    const tone = getTagTone(entry.tag);
                    return (
                      <div key={entry.tag}>
                        <Link
                          to={`/tag/${encodeURIComponent(entry.tag)}`}
                          data-testid={`directory-tag-${entry.tag}`}
                          className="-mx-2.5 flex items-center justify-between rounded-lg px-2.5 py-2.5 transition-colors hover:bg-[var(--bg-hover)]"
                        >
                          <span className="flex items-center gap-2.5">
                            <span
                              aria-hidden="true"
                              className={`h-2.5 w-2.5 shrink-0 rounded-full ${tone.dotClass}`}
                            />
                            <span className="text-[14px] font-medium text-[var(--text-primary)]">
                              {entry.tag}
                            </span>
                          </span>
                          <span className="flex items-center gap-2 text-[12.5px] tabular-nums text-[var(--text-muted)]">
                            <span>{entry.count}</span>
                            <ChevronRight className="h-3.5 w-3.5 text-[var(--text-faint)]" />
                          </span>
                        </Link>
                      </div>
                    );
                  })
                )}
              </div>
            )}
          </section>
        </div>
      ) : serverHits !== null ? (
        /* Server Full-Text Search Results — Bare Matter-Style Rows Directly on Pure White */
        <div data-testid="search-results">
          {serverHits.length === 0 ? (
            <div className="py-16 text-center">
              <p className="text-[15px] font-medium text-[var(--text-primary)]">
                No matches for “{trimmedQuery}”
              </p>
              <p className="mt-1 text-[12.5px] text-[var(--text-muted)]">
                Try broadening the filter or searching another phrase.
              </p>
            </div>
          ) : (
            <div className="divide-y divide-[var(--border-hairline)]">
              {serverHits.map((hit, idx) => {
                const matchedItem = itemById.get(hit.library_item_id);
                const domain = matchedItem?.article.source_domain.replace(/^www\./, '') || '';
                const targetHref =
                  hit.hit_type === 'highlight' || hit.hit_type === 'note'
                    ? `/item/${hit.library_item_id}?notebook=1`
                    : `/item/${hit.library_item_id}`;
                const rawSnippet = (hit.snippet || '').trim();
                const cleanedSnippet =
                  domain && rawSnippet.toLowerCase().startsWith(domain.toLowerCase())
                    ? rawSnippet.slice(domain.length).replace(/^\s*[·•-]\s*/, '').trim()
                    : rawSnippet;

                return (
                  <div key={`${hit.hit_type}-${hit.library_item_id}-${hit.locator_id || idx}`}>
                    <Link
                      to={targetHref}
                      onClick={() => commitRecentSearch(trimmedQuery)}
                      data-testid={`search-hit-${hit.library_item_id}-${idx}`}
                      className="group -mx-2.5 flex items-center justify-between gap-4 rounded-lg px-2.5 py-3.5 transition-colors hover:bg-[var(--bg-hover)]"
                    >
                      <div className="flex min-w-0 flex-1 items-center gap-3.5">
                        <span
                          aria-hidden="true"
                          className={[
                            'flex h-[34px] w-[34px] shrink-0 items-center justify-center rounded-lg text-[13px] font-semibold',
                            getDomainMonogramStyle(domain || hit.authors[0] || hit.title),
                          ].join(' ')}
                        >
                          {domain
                            ? getDomainMonogram(domain)
                            : getDomainMonogram(hit.authors[0] || hit.title)}
                        </span>
                        <div className="min-w-0 flex-1">
                          <div className="truncate text-[14.5px] font-semibold leading-snug tracking-[-0.012em] text-[var(--text-primary)]">
                            {renderHighlightedText(hit.title, trimmedQuery)}
                          </div>
                          <div className="mt-0.5 truncate text-[12.5px] text-[var(--text-muted)]">
                            {hit.authors[0] && <span>{hit.authors[0]}</span>}
                            {hit.authors[0] && domain && <span aria-hidden="true"> · </span>}
                            {domain && <span>{domain}</span>}
                            {cleanedSnippet && (
                              <>
                                {(hit.authors[0] || domain) && <span aria-hidden="true"> · </span>}
                                <span>
                                  {hit.hit_type === 'highlight' ? '“' : ''}
                                  {renderHighlightedText(cleanedSnippet, trimmedQuery)}
                                  {hit.hit_type === 'highlight' ? '”' : ''}
                                </span>
                              </>
                            )}
                          </div>
                        </div>
                      </div>

                      <div className="flex shrink-0 items-center gap-2 text-[11.5px] text-[var(--text-faint)]">
                        {hit.hit_type !== 'article' && <HitTypeBadge hitType={hit.hit_type} />}
                        <span>{formatStateLabel(hit.state)}</span>
                      </div>
                    </Link>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      ) : (
        /* Client-Side Instant Fallback Results (Borderless) */
        <div className="space-y-6" data-testid="search-results">
          {contentScope !== 'highlights' && (
            <section>
              {filteredItems.length === 0 ? (
                <p className="py-8 text-center text-[13px] text-[var(--text-muted)]">
                  No matching articles found.
                </p>
              ) : (
                <div className="divide-y divide-[var(--border-hairline)]">
                  {filteredItems.map((item) => (
                    <div key={item.id}>
                      <ArticleRow
                        item={item}
                        availableTags={availableTags}
                        highlightCount={highlightCountByItem[item.id] || 0}
                        onToggleArchive={async (it) => {
                          const next = it.state === 'archive' ? 'queue' : 'archive';
                          await api.updateLibraryItem(it.id, { state: next });
                          setAllItems((prev) =>
                            prev.map((x) => (x.id === it.id ? { ...x, state: next } : x)),
                          );
                          showToast(next === 'archive' ? 'Archived' : 'Moved to Queue');
                        }}
                        onToggleFavorite={async (it) => {
                          const next = !it.is_favorite;
                          await api.updateLibraryItem(it.id, { is_favorite: next });
                          setAllItems((prev) =>
                            prev.map((x) => (x.id === it.id ? { ...x, is_favorite: next } : x)),
                          );
                        }}
                        onUpdateTags={async (it, nextTags) => {
                          const updated = await api.updateLibraryItem(it.id, { tags: nextTags });
                          setAllItems((prev) =>
                            prev.map((x) => (x.id === it.id ? updated : x)),
                          );
                        }}
                        onDelete={async (it) => {
                          await api.deleteLibraryItem(it.id);
                          setAllItems((prev) => prev.filter((x) => x.id !== it.id));
                          showToast('Removed from library');
                        }}
                        onTagClick={(tag) => navigate(`/tag/${encodeURIComponent(tag)}`)}
                      />
                    </div>
                  ))}
                </div>
              )}
            </section>
          )}

          {contentScope !== 'articles' && filteredHighlights.length > 0 && (
            <section>
              <h2 className="mb-1.5 text-[12px] font-medium text-[var(--text-faint)]">
                Highlights &amp; Notes ({filteredHighlights.length})
              </h2>
              <div className="divide-y divide-[var(--border-hairline)]">
                {filteredHighlights.map((entry) => {
                  const dotVar = `var(--hl-${entry.annotation.color || 'yellow'}-dot)`;
                  return (
                    <div key={entry.annotation.id}>
                      <Link
                        to={`/item/${entry.annotation.library_item_id}?highlight=${entry.annotation.id}&notebook=1`}
                        onClick={() => commitRecentSearch(trimmedQuery)}
                        className="-mx-2.5 block rounded-lg px-2.5 py-3.5 transition-colors hover:bg-[var(--bg-hover)]"
                      >
                        <div className="flex items-center gap-2 text-[12px] text-[var(--text-muted)]">
                          <span
                            aria-hidden="true"
                            style={{ backgroundColor: dotVar }}
                            className="h-2 w-2 shrink-0 rounded-full"
                          />
                          <span className="font-medium text-[var(--text-primary)]">
                            {renderHighlightedText(entry.article_title, trimmedQuery)}
                          </span>
                          <span>·</span>
                          <span>{entry.article_domain || entry.source_domain}</span>
                        </div>
                        <p className="mt-1.5 font-editorial text-[14.5px] leading-relaxed text-[var(--text-primary)]">
                          “{renderHighlightedText(entry.annotation.quoted_text, trimmedQuery)}”
                        </p>
                        {entry.annotation.note_body.trim() && (
                          <p className="mt-1 text-[12.5px] leading-relaxed text-[var(--text-secondary)]">
                            {renderHighlightedText(entry.annotation.note_body, trimmedQuery)}
                          </p>
                        )}
                      </Link>
                    </div>
                  );
                })}
              </div>
            </section>
          )}
        </div>
      )}
    </AppShell>
  );
}
