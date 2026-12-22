import { useEffect, useMemo, useRef, useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import {
  Archive,
  ArrowUpDown,
  ChevronDown,
  ChevronRight,
  ChevronUp,
  FileText,
  Hash,
  Headphones,
  Highlighter,
  Library,
  Mail,
  MoreHorizontal,
  PlaySquare,
  Search as SearchIcon,
  Star,
  X,
} from 'lucide-react';
import { AppShell } from '../components/AppShell';
import { ArticleRow } from '../components/ArticleRow';
import { useApi } from '../lib/useApi';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { useToast } from '../lib/toast';
import type { LibraryItem, NotebookEntry } from '../types/api';

type SearchScope = 'all' | 'queue';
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

const FORMAT_BUCKETS = [
  { key: 'articles', title: 'Articles', icon: FileText },
  { key: 'newsletters', title: 'Newsletters', icon: Mail },
  { key: 'pdfs', title: 'PDFs', icon: FileText },
  { key: 'youtube', title: 'YouTube', icon: PlaySquare },
  { key: 'podcasts', title: 'Podcasts', icon: Headphones },
] as const;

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

/**
 * ReaderPod Search & Library Directory (aligned with `LibrarySearchView.swift`):
 * - Short focused search input ("Search your library") + segmented scope (`All Library | Queue`)
 * - When query is empty: full-width grouped horizontal directory sections on #F3F3F5/#0B0B0D canvas:
 *   Collections, Sources, Formats, Tags.
 * - When query is non-empty: instant filtered Library articles + Highlights & Notes.
 */
export function SearchPage() {
  const api = useApi();
  const navigate = useNavigate();
  const location = useLocation();
  const { showToast } = useToast();
  const searchInputRef = useRef<HTMLInputElement>(null);

  const [query, setQuery] = useState('');
  const [scope, setScope] = useState<SearchScope>('all');
  const [allItems, setAllItems] = useState<LibraryItem[]>([]);
  const [allHighlights, setAllHighlights] = useState<NotebookEntry[]>([]);
  const [serverTagCounts, setServerTagCounts] = useState<Record<string, number> | null>(null);
  const [loading, setLoading] = useState(true);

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
      // Honest 404 fallback: Staging backend may not expose /v1/library/tags yet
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

  const trimmedQuery = query.trim().toLowerCase();

  const filteredItems = useMemo(() => {
    if (!trimmedQuery) return [];
    return allItems.filter((item) => {
      if (scope === 'queue' && item.state !== 'queue') return false;
      return (
        item.article.title.toLowerCase().includes(trimmedQuery) ||
        item.article.source_domain.toLowerCase().includes(trimmedQuery) ||
        item.article.authors.some((a) => a.toLowerCase().includes(trimmedQuery)) ||
        item.tags.some((t) => t.toLowerCase().includes(trimmedQuery)) ||
        item.note.toLowerCase().includes(trimmedQuery)
      );
    });
  }, [allItems, scope, trimmedQuery]);

  const filteredHighlights = useMemo(() => {
    if (!trimmedQuery) return [];
    const queueItemIds =
      scope === 'queue'
        ? new Set(allItems.filter((i) => i.state === 'queue').map((i) => i.id))
        : null;
    return allHighlights.filter((entry) => {
      if (queueItemIds && !queueItemIds.has(entry.annotation.library_item_id)) return false;
      return (
        entry.article_title.toLowerCase().includes(trimmedQuery) ||
        entry.annotation.quoted_text.toLowerCase().includes(trimmedQuery) ||
        entry.annotation.note_body.toLowerCase().includes(trimmedQuery)
      );
    });
  }, [allHighlights, allItems, scope, trimmedQuery]);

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

  return (
    <AppShell
      queueUnreadCount={queueUnreadCount}
      notebookEntryCount={loading ? undefined : collectionCounts.highlights}
    >
      {/* Focused Header + Search Input + Scope Toggle */}
      <header className="space-y-3.5">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <h1 className="text-[26px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
            Search
          </h1>

          <div
            role="tablist"
            aria-label="Search scope"
            data-testid="search-scope-picker"
            className="inline-flex rounded-full bg-[var(--bg-control)] p-0.5"
          >
            {([
              { id: 'all', label: 'All Library' },
              { id: 'queue', label: 'Queue' },
            ] as const).map((tab) => {
              const active = scope === tab.id;
              return (
                <button
                  key={tab.id}
                  type="button"
                  role="tab"
                  aria-selected={active}
                  onClick={() => setScope(tab.id)}
                  className={[
                    'rounded-full px-3.5 py-1 text-xs font-semibold transition-all',
                    active
                      ? 'bg-[var(--bg-active)] text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)]'
                      : 'text-[var(--text-secondary)] hover:text-[var(--text-primary)]',
                  ].join(' ')}
                >
                  {tab.label}
                </button>
              );
            })}
          </div>
        </div>

        <div className="relative">
          <SearchIcon className="pointer-events-none absolute left-4 top-1/2 h-4 w-4 -translate-y-1/2 text-[var(--text-faint)]" />
          <input
            ref={searchInputRef}
            type="search"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="Search your library"
            aria-label="Search your library"
            data-testid="search-library-input"
            className="w-full rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-elevated)] py-3 pl-11 pr-10 text-sm text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-link)] focus:bg-[var(--bg-card)] focus:outline-none"
          />
          {query && (
            <button
              type="button"
              onClick={() => setQuery('')}
              aria-label="Clear search"
              className="absolute right-3 top-1/2 -translate-y-1/2 rounded-full p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)]"
            >
              <X className="h-4 w-4" />
            </button>
          )}
        </div>
      </header>

      {/* Empty Query -> Full-Width Grouped Library Directory (`LibrarySearchView.swift`) */}
      {!trimmedQuery ? (
        <div className="mt-6 space-y-6" data-testid="search-library-directory">
          {/* 1. Collections */}
          <section aria-label="Collections">
            <div className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs">
              {[
                {
                  to: '/all',
                  label: 'All Library',
                  count: collectionCounts.all,
                  icon: Library,
                  iconClass: 'text-indigo-500 dark:text-indigo-400',
                },
                {
                  to: '/favorites',
                  label: 'Favorites',
                  count: collectionCounts.favorites,
                  icon: Star,
                  iconClass: 'text-amber-500 dark:text-amber-400',
                },
                {
                  to: '/highlights',
                  label: 'Highlights',
                  count: collectionCounts.highlights,
                  icon: Highlighter,
                  iconClass: 'text-orange-500 dark:text-orange-400',
                },
                {
                  to: '/archive',
                  label: 'Archive',
                  count: collectionCounts.archive,
                  icon: Archive,
                  iconClass: 'text-[var(--text-muted)]',
                },
              ].map(({ to, label, count, icon: Icon, iconClass }) => (
                <Link
                  key={to}
                  to={to}
                  data-testid={`directory-collection-${label.toLowerCase().replace(/\s+/g, '-')}`}
                  className="flex items-center justify-between px-4 py-3.5 transition-colors first:rounded-t-2xl last:rounded-b-2xl hover:bg-[var(--bg-hover)] sm:px-5"
                >
                  <span className="flex items-center gap-3.5">
                    <Icon className={`h-5 w-5 shrink-0 ${iconClass}`} />
                    <span className="text-[15px] font-medium text-[var(--text-primary)]">
                      {label}
                    </span>
                  </span>
                  <span className="flex items-center gap-2 text-sm tabular-nums text-[var(--text-muted)]">
                    <span>{loading ? '–' : count}</span>
                    <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
                  </span>
                </Link>
              ))}
            </div>
          </section>

          {/* 2. Sources (Collapsible) */}
          <section aria-label="Sources">
            <button
              type="button"
              onClick={() => setShowsSources((v) => !v)}
              aria-expanded={showsSources}
              data-testid="directory-section-sources"
              className="mb-2 flex w-full items-center justify-between px-1 py-1 text-sm font-semibold text-[var(--text-secondary)]"
            >
              <span>Sources</span>
              {showsSources ? (
                <ChevronDown className="h-4 w-4 text-[var(--text-faint)]" />
              ) : (
                <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
              )}
            </button>

            {showsSources && (
              <div className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs">
                {sources.length === 0 ? (
                  <p className="px-5 py-4 text-sm text-[var(--text-muted)]">
                    Sources will appear here when you save articles.
                  </p>
                ) : (
                  <>
                    {visibleSources.map((src) => (
                      <Link
                        key={src.domain}
                        to={`/source/${encodeURIComponent(src.domain)}`}
                        data-testid={`directory-source-${src.domain}`}
                        className="flex items-center justify-between px-4 py-3 transition-colors first:rounded-t-2xl last:rounded-b-2xl hover:bg-[var(--bg-hover)] sm:px-5"
                      >
                        <span className="flex min-w-0 items-center gap-3">
                          <span
                            aria-hidden="true"
                            className={[
                              'flex h-7 w-7 shrink-0 items-center justify-center rounded-lg text-xs font-semibold',
                              getDomainMonogramStyle(src.domain),
                            ].join(' ')}
                          >
                            {getDomainMonogram(src.domain)}
                          </span>
                          <span className="truncate text-[14.5px] font-medium text-[var(--text-primary)]">
                            {src.domain}
                          </span>
                        </span>
                        <span className="flex items-center gap-2 text-sm tabular-nums text-[var(--text-muted)]">
                          <span>{src.count}</span>
                          <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
                        </span>
                      </Link>
                    ))}
                    {sources.length > 4 && (
                      <button
                        type="button"
                        onClick={() => setShowAllSources((v) => !v)}
                        data-testid="directory-sources-toggle"
                        className="flex w-full items-center gap-3 px-4 py-3 text-left text-sm font-medium text-[var(--accent-link)] transition-colors last:rounded-b-2xl hover:bg-[var(--bg-hover)] sm:px-5"
                      >
                        {showAllSources ? (
                          <ChevronUp className="h-4 w-4" />
                        ) : (
                          <MoreHorizontal className="h-4 w-4" />
                        )}
                        <span>{showAllSources ? 'Show Less' : 'Show All Sources'}</span>
                      </button>
                    )}
                  </>
                )}
              </div>
            )}
          </section>

          {/* 3. Formats (Collapsible) */}
          <section aria-label="Formats">
            <button
              type="button"
              onClick={() => setShowsFormats((v) => !v)}
              aria-expanded={showsFormats}
              data-testid="directory-section-formats"
              className="mb-2 flex w-full items-center justify-between px-1 py-1 text-sm font-semibold text-[var(--text-secondary)]"
            >
              <span>Formats</span>
              {showsFormats ? (
                <ChevronDown className="h-4 w-4 text-[var(--text-faint)]" />
              ) : (
                <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
              )}
            </button>

            {showsFormats && (
              <div className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs">
                {FORMAT_BUCKETS.map(({ key, title, icon: Icon }) => (
                  <Link
                    key={key}
                    to={`/format/${key}`}
                    data-testid={`directory-format-${key}`}
                    className="flex items-center justify-between px-4 py-3 transition-colors first:rounded-t-2xl last:rounded-b-2xl hover:bg-[var(--bg-hover)] sm:px-5"
                  >
                    <span className="flex items-center gap-3.5">
                      <Icon className="h-4 w-4 shrink-0 text-[var(--text-secondary)]" />
                      <span className="text-[14.5px] font-medium text-[var(--text-primary)]">
                        {title}
                      </span>
                    </span>
                    <span className="flex items-center gap-2 text-sm tabular-nums text-[var(--text-muted)]">
                      <span>{countFormat(allItems, key)}</span>
                      <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
                    </span>
                  </Link>
                ))}
              </div>
            )}
          </section>

          {/* 4. Tags (Collapsible + Sort Control) */}
          <section aria-label="Tags">
            <div className="mb-2 flex items-center justify-between gap-2 px-1">
              <button
                type="button"
                onClick={() => setShowsTags((v) => !v)}
                aria-expanded={showsTags}
                data-testid="directory-section-tags"
                className="flex flex-1 items-center justify-between py-1 text-sm font-semibold text-[var(--text-secondary)]"
              >
                <span>Tags</span>
                {showsTags ? (
                  <ChevronDown className="h-4 w-4 text-[var(--text-faint)]" />
                ) : (
                  <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
                )}
              </button>

              {showsTags && sortedTags.length > 0 && (
                <div className="inline-flex items-center gap-1 text-xs text-[var(--text-muted)]">
                  <ArrowUpDown className="h-3.5 w-3.5" />
                  <select
                    aria-label="Sort tags"
                    value={tagSort}
                    onChange={(e) => setTagSort(e.target.value as TagSortOrder)}
                    data-testid="directory-tags-sort"
                    className="rounded-lg bg-transparent py-0.5 text-xs font-medium text-[var(--text-secondary)] focus:outline-none"
                  >
                    <option value="recent">Recently Used</option>
                    <option value="count">Most Saved</option>
                    <option value="alpha">A–Z</option>
                  </select>
                </div>
              )}
            </div>

            {showsTags && (
              <div className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs">
                {sortedTags.length === 0 ? (
                  <p className="px-5 py-4 text-sm text-[var(--text-muted)]">
                    Tags you add to saved items will appear here.
                  </p>
                ) : (
                  sortedTags.map((entry) => (
                    <Link
                      key={entry.tag}
                      to={`/tag/${encodeURIComponent(entry.tag)}`}
                      data-testid={`directory-tag-${entry.tag}`}
                      className="flex items-center justify-between px-4 py-3 transition-colors first:rounded-t-2xl last:rounded-b-2xl hover:bg-[var(--bg-hover)] sm:px-5"
                    >
                      <span className="flex items-center gap-3">
                        <Hash className="h-4 w-4 text-[var(--text-faint)]" />
                        <span className="text-[14.5px] font-medium text-[var(--text-primary)]">
                          {entry.tag}
                        </span>
                      </span>
                      <span className="flex items-center gap-2 text-sm tabular-nums text-[var(--text-muted)]">
                        <span>{entry.count}</span>
                        <ChevronRight className="h-4 w-4 text-[var(--text-faint)]" />
                      </span>
                    </Link>
                  ))
                )}
              </div>
            )}
          </section>
        </div>
      ) : (
        /* Active Search Results */
        <div className="mt-6 space-y-6" data-testid="search-results">
          <section>
            <h2 className="mb-2 px-1 text-xs font-semibold uppercase tracking-[0.05em] text-[var(--text-faint)]">
              Library ({filteredItems.length})
            </h2>
            {filteredItems.length === 0 ? (
              <div className="rp-card px-5 py-6 text-center text-sm text-[var(--text-muted)]">
                No matching articles found.
              </div>
            ) : (
              <div className="rp-card divide-y divide-[var(--border-hairline)] shadow-xs">
                {filteredItems.map((item) => (
                  <ArticleRow
                    key={item.id}
                    item={item}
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
                    onDelete={async (it) => {
                      await api.deleteLibraryItem(it.id);
                      setAllItems((prev) => prev.filter((x) => x.id !== it.id));
                      showToast('Removed from library');
                    }}
                    onTagClick={(tag) => navigate(`/tag/${encodeURIComponent(tag)}`)}
                  />
                ))}
              </div>
            )}
          </section>

          <section>
            <h2 className="mb-2 px-1 text-xs font-semibold uppercase tracking-[0.05em] text-[var(--text-faint)]">
              Highlights & Notes ({filteredHighlights.length})
            </h2>
            {filteredHighlights.length === 0 ? (
              <div className="rp-card px-5 py-6 text-center text-sm text-[var(--text-muted)]">
                No matching highlights found.
              </div>
            ) : (
              <div className="space-y-2.5">
                {filteredHighlights.map((entry) => (
                  <Link
                    key={entry.annotation.id}
                    to={`/item/${entry.annotation.library_item_id}?highlight=${entry.annotation.id}&notebook=1`}
                    className="rp-card block px-4 py-3.5 transition-colors hover:bg-[var(--bg-hover)]"
                  >
                    <div className="flex items-center gap-2 text-xs text-[var(--text-muted)]">
                      <Highlighter className="h-3.5 w-3.5 text-[var(--hl-yellow-dot)]" />
                      <span className="font-semibold text-[var(--text-primary)]">
                        {entry.article_title}
                      </span>
                      <span>·</span>
                      <span>{entry.article_domain || entry.source_domain}</span>
                    </div>
                    <p className="mt-1.5 border-l-[3px] border-l-[var(--hl-yellow-dot)] pl-3 font-editorial text-[14.5px] leading-relaxed text-[var(--text-primary)]">
                      “{entry.annotation.quoted_text}”
                    </p>
                    {entry.annotation.note_body.trim() && (
                      <p className="mt-2 text-xs leading-relaxed text-[var(--text-secondary)]">
                        {entry.annotation.note_body}
                      </p>
                    )}
                  </Link>
                ))}
              </div>
            )}
          </section>
        </div>
      )}
    </AppShell>
  );
}
