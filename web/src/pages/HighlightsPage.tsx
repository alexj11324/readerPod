import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  Check,
  ChevronDown,
  ChevronRight,
  Copy,
  Globe,
  Highlighter,
  Pencil,
  Search,
  StickyNote,
  Trash2,
} from 'lucide-react';
import { AppShell } from '../components/AppShell';
import { useApi } from '../lib/useApi';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { useToast } from '../lib/toast';
import type { HighlightColor, LibraryItem, NotebookEntry } from '../types/api';

const LEFT_BORDER_COLOR: Record<HighlightColor, string> = {
  yellow: 'border-l-[var(--hl-yellow-dot)]',
  blue: 'border-l-[var(--hl-blue-dot)]',
  green: 'border-l-[var(--hl-green-dot)]',
  pink: 'border-l-[var(--hl-pink-dot)]',
  purple: 'border-l-[var(--hl-purple-dot)]',
};

interface GroupedNotebookArticle {
  libraryItemId: string;
  articleTitle: string;
  domain: string;
  tags: string[];
  articleNote: string;
  entries: NotebookEntry[];
}

async function copyToClipboard(text: string): Promise<void> {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
    }
  } catch {
    // ignore
  }
}

/**
 * Global Highlights & Notes Page (aligned with `NotebookView.swift`):
 * - Includes article-note-only items (items with non-empty `note` even if 0 highlights)
 * - Grouped in ReaderPod `.rp-card` cards with Article Note FIRST (Edit / Copy / Delete)
 *   followed by highlights in document order
 */
export function HighlightsPage() {
  const api = useApi();
  const { showToast } = useToast();

  const [entries, setEntries] = useState<NotebookEntry[]>([]);
  const [libraryItems, setLibraryItems] = useState<LibraryItem[]>([]);
  const [filterQuery, setFilterQuery] = useState('');
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [editingNoteItemId, setEditingNoteItemId] = useState<string | null>(null);
  const [noteDraft, setNoteDraft] = useState('');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    setLoading(true);
    Promise.all([
      api.listAllNotebookAnnotations(),
      api.listLibraryItems({ limit: 100 }).catch(() => ({ items: [] })),
    ])
      .then(([nbRes, libRes]) => {
        if (!active) return;
        setEntries(nbRes.items || []);
        setLibraryItems(libRes.items || []);
      })
      .catch((err) => {
        if (active) setError(err instanceof Error ? err.message : 'Unable to load highlights.');
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [api]);

  const groups = useMemo<GroupedNotebookArticle[]>(() => {
    const itemById = new Map<string, LibraryItem>();
    for (const it of libraryItems) {
      itemById.set(it.id, it);
    }

    const map = new Map<string, GroupedNotebookArticle>();

    for (const entry of entries) {
      const lid = entry.annotation.library_item_id;
      const matchedItem = itemById.get(lid);
      const existing = map.get(lid);
      if (existing) {
        existing.entries.push(entry);
      } else {
        map.set(lid, {
          libraryItemId: lid,
          articleTitle: matchedItem?.article.title || entry.article_title,
          domain: matchedItem?.article.source_domain || entry.article_domain || entry.source_domain,
          tags: matchedItem?.tags || entry.tags || [],
          articleNote: (matchedItem?.note || '').trim(),
          entries: [entry],
        });
      }
    }

    // Include article-note-only items (0 highlights, non-empty article note) matching NotebookView.swift
    for (const item of libraryItems) {
      const trimmedNote = item.note.trim();
      if (!trimmedNote || map.has(item.id)) continue;
      map.set(item.id, {
        libraryItemId: item.id,
        articleTitle: item.article.title,
        domain: item.article.source_domain,
        tags: item.tags || [],
        articleNote: trimmedNote,
        entries: [],
      });
    }

    const q = filterQuery.trim().toLowerCase();
    const allGroups = Array.from(map.values());
    if (!q) return allGroups;

    return allGroups
      .map((group) => {
        const titleOrDomainMatches =
          group.articleTitle.toLowerCase().includes(q) ||
          group.domain.toLowerCase().includes(q) ||
          group.articleNote.toLowerCase().includes(q);
        const matchingEntries = group.entries.filter(
          (e) =>
            e.annotation.quoted_text.toLowerCase().includes(q) ||
            e.annotation.note_body.toLowerCase().includes(q),
        );
        if (!titleOrDomainMatches && matchingEntries.length === 0) return null;
        return {
          ...group,
          entries: titleOrDomainMatches ? group.entries : matchingEntries,
        };
      })
      .filter((g): g is GroupedNotebookArticle => g !== null);
  }, [entries, libraryItems, filterQuery]);

  async function saveArticleNote(itemId: string, nextNote: string) {
    const cleaned = nextNote.trim();
    const prevItems = libraryItems;
    setLibraryItems((prev) =>
      prev.map((it) => (it.id === itemId ? { ...it, note: cleaned } : it)),
    );
    setEditingNoteItemId(null);
    try {
      await api.updateLibraryItem(itemId, { note: cleaned });
      showToast(cleaned ? 'Article note updated' : 'Article note deleted');
    } catch {
      setLibraryItems(prevItems);
      showToast('Could not update article note');
    }
  }

  const unfilteredNotebookCount = useMemo(() => {
    const annotatedItemIds = new Set(entries.map((e) => e.annotation.library_item_id));
    const noteOnlyCount = libraryItems.filter(
      (it) => it.note.trim().length > 0 && !annotatedItemIds.has(it.id),
    ).length;
    return entries.length + noteOnlyCount;
  }, [entries, libraryItems]);

  const totalCount = useMemo(() => {
    const noteOnly = groups.filter((g) => g.entries.length === 0 && g.articleNote).length;
    const visibleHighlights = groups.reduce((acc, g) => acc + g.entries.length, 0);
    return visibleHighlights + noteOnly;
  }, [groups]);

  return (
    <AppShell notebookEntryCount={loading ? undefined : unfilteredNotebookCount}>
      <header className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-baseline gap-2.5">
          <h1 className="text-[28px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
            Notebook
          </h1>
          {!loading && (
            <span className="text-[13px] font-medium tabular-nums text-[var(--text-faint)]">
              {totalCount}
            </span>
          )}
        </div>

        <div className="relative w-full sm:w-64">
          <Search className="pointer-events-none absolute left-3.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--text-faint)]" />
          <input
            type="search"
            value={filterQuery}
            onChange={(e) => setFilterQuery(e.target.value)}
            placeholder="Filter highlights & notes…"
            aria-label="Filter highlights"
            className="h-9 w-full rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-elevated)] pl-9 pr-3 text-xs text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-link)] focus:bg-[var(--bg-card)] focus:outline-none"
          />
        </div>
      </header>

      <div className="mt-5">
        {loading ? (
          <div className="space-y-4">
            {[0, 1, 2].map((idx) => (
              <div
                key={idx}
                className="rp-card h-32 animate-pulse bg-[var(--bg-card)]/70"
              />
            ))}
          </div>
        ) : error ? (
          <div className="rp-card p-6 text-center text-sm text-[var(--text-secondary)]">
            {error}
          </div>
        ) : groups.length === 0 ? (
          <div className="rp-card px-6 py-16 text-center" data-testid="highlights-empty-state">
            <Highlighter className="mx-auto h-6 w-6 text-[var(--text-faint)]" />
            <h2 className="mt-3 text-[16px] font-semibold text-[var(--text-primary)]">
              No Highlights or Notes Yet
            </h2>
            <p className="mt-1.5 text-xs text-[var(--text-muted)]">
              Highlights and notes you capture across your library will appear here.
            </p>
          </div>
        ) : (
          <div className="space-y-4">
            {groups.map((group) => {
              const isCollapsed = Boolean(collapsed[group.libraryItemId]);
              const monogram = getDomainMonogram(group.domain, group.articleTitle);
              const monogramStyle = getDomainMonogramStyle(group.domain);
              const isEditingNote = editingNoteItemId === group.libraryItemId;

              return (
                <section
                  key={group.libraryItemId}
                  data-testid={`highlights-group-${group.libraryItemId}`}
                  className="rp-card overflow-hidden shadow-xs"
                >
                  {/* Article Card Header */}
                  <div className="flex items-center justify-between gap-3 border-b border-[var(--border-hairline)] px-4 py-3.5 sm:px-5">
                    <div className="flex min-w-0 items-center gap-3">
                      <button
                        type="button"
                        onClick={() =>
                          setCollapsed((prev) => ({
                            ...prev,
                            [group.libraryItemId]: !prev[group.libraryItemId],
                          }))
                        }
                        aria-expanded={!isCollapsed}
                        aria-label={`Toggle notes and highlights for ${group.articleTitle}`}
                        className="rounded-lg p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)]"
                      >
                        {isCollapsed ? (
                          <ChevronRight className="h-4 w-4" />
                        ) : (
                          <ChevronDown className="h-4 w-4" />
                        )}
                      </button>

                      <span
                        aria-hidden="true"
                        className={[
                          'flex h-8 w-8 shrink-0 items-center justify-center rounded-lg text-xs font-semibold',
                          monogramStyle,
                        ].join(' ')}
                      >
                        {monogram}
                      </span>

                      <div className="min-w-0">
                        <Link
                          to={`/item/${group.libraryItemId}?notebook=1`}
                          className="block truncate text-[15px] font-semibold tracking-[-0.015em] text-[var(--text-primary)] hover:text-[var(--accent-link)]"
                        >
                          {group.articleTitle}
                        </Link>
                        <div className="flex items-center gap-1.5 text-xs text-[var(--text-muted)]">
                          <span>{group.domain.replace(/^www\./, '')}</span>
                          {group.tags.slice(0, 2).map((tag) => (
                            <span
                              key={tag}
                              className="rounded-full bg-[var(--bg-subtle)] px-2 py-0.5 text-[10.5px]"
                            >
                              #{tag}
                            </span>
                          ))}
                        </div>
                      </div>
                    </div>

                    <div className="flex shrink-0 items-center gap-1.5">
                      {group.articleNote && group.entries.length === 0 && (
                        <span className="inline-flex items-center gap-1 rounded-full bg-[var(--accent-link-bg)] px-2.5 py-0.5 text-xs font-semibold text-[var(--accent-link)]">
                          <StickyNote className="h-3 w-3" />
                          Note
                        </span>
                      )}
                      {group.entries.length > 0 && (
                        <span className="inline-flex items-center gap-1 rounded-full bg-[var(--badge-hl-bg)] px-2.5 py-0.5 text-xs font-semibold tabular-nums text-[var(--badge-hl-fg)]">
                          <Highlighter className="h-3 w-3" />
                          {group.entries.length}
                        </span>
                      )}
                    </div>
                  </div>

                  {/* Expanded Body: Article Note FIRST, then Highlights */}
                  {!isCollapsed && (
                    <div className="space-y-3 p-4 sm:p-5">
                      {group.articleNote && (
                        <div
                          data-testid={`highlights-article-note-${group.libraryItemId}`}
                          className="rounded-xl border border-[var(--border-hairline)] border-l-[3px] border-l-[var(--accent-link)] bg-[var(--bg-subtle)]/70 p-3.5"
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="inline-flex items-center gap-1.5 text-[11px] font-semibold uppercase tracking-[0.04em] text-[var(--accent-link)]">
                              <StickyNote className="h-3 w-3" />
                              Article Note
                            </span>
                            <div className="flex items-center gap-1">
                              {!isEditingNote && (
                                <button
                                  type="button"
                                  onClick={() => {
                                    setEditingNoteItemId(group.libraryItemId);
                                    setNoteDraft(group.articleNote);
                                  }}
                                  aria-label="Edit article note"
                                  title="Edit note"
                                  className="rounded-lg p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                                >
                                  <Pencil className="h-3.5 w-3.5" />
                                </button>
                              )}
                              <button
                                type="button"
                                onClick={async () => {
                                  await copyToClipboard(group.articleNote);
                                  showToast('Article note copied');
                                }}
                                aria-label="Copy article note"
                                title="Copy note"
                                className="rounded-lg p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                              >
                                <Copy className="h-3.5 w-3.5" />
                              </button>
                              <button
                                type="button"
                                onClick={() => void saveArticleNote(group.libraryItemId, '')}
                                aria-label="Delete article note"
                                title="Delete note"
                                className="rounded-lg p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-red-600 dark:hover:text-red-400"
                              >
                                <Trash2 className="h-3.5 w-3.5" />
                              </button>
                            </div>
                          </div>

                          {isEditingNote ? (
                            <div className="mt-2 space-y-2">
                              <textarea
                                rows={2}
                                value={noteDraft}
                                onChange={(e) => setNoteDraft(e.target.value)}
                                className="w-full resize-none rounded-lg border border-[var(--accent-link)] bg-[var(--bg-card)] p-2 text-sm text-[var(--text-primary)] focus:outline-none"
                              />
                              <div className="flex justify-end gap-2">
                                <button
                                  type="button"
                                  onClick={() => setEditingNoteItemId(null)}
                                  className="rounded-full px-3 py-1 text-xs font-medium text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                                >
                                  Cancel
                                </button>
                                <button
                                  type="button"
                                  onClick={() => void saveArticleNote(group.libraryItemId, noteDraft)}
                                  className="inline-flex items-center gap-1 rounded-full bg-[var(--accent-link)] px-3 py-1 text-xs font-semibold text-white"
                                >
                                  <Check className="h-3 w-3" />
                                  Save
                                </button>
                              </div>
                            </div>
                          ) : (
                            <p className="mt-1.5 text-[13.5px] leading-relaxed text-[var(--text-primary)]">
                              {group.articleNote}
                            </p>
                          )}
                        </div>
                      )}

                      {group.entries.map(({ annotation }) => {
                        const isOpenWeb =
                          annotation.source_context === 'web' || !annotation.start_locator_id;
                        return (
                          <Link
                            key={annotation.id}
                            to={`/item/${annotation.library_item_id}?highlight=${annotation.id}&notebook=1`}
                            data-testid={`highlight-index-card-${annotation.id}`}
                            className={[
                              'block rounded-xl border border-[var(--border-hairline)] border-l-[3px] bg-[var(--bg-card)] px-4 py-3 transition-colors hover:bg-[var(--bg-hover)]',
                              LEFT_BORDER_COLOR[annotation.color] || LEFT_BORDER_COLOR.yellow,
                            ].join(' ')}
                          >
                            <div className="flex items-start justify-between gap-3">
                              <p className="font-editorial text-[15px] leading-[1.6] text-[var(--text-primary)]">
                                “{annotation.quoted_text}”
                              </p>
                              {isOpenWeb && (
                                <span
                                  data-testid={`highlight-open-web-badge-${annotation.id}`}
                                  className="inline-flex shrink-0 items-center gap-1 rounded-full bg-[var(--bg-subtle)] px-2.5 py-0.5 text-[10.5px] font-medium text-[var(--text-secondary)]"
                                >
                                  <Globe className="h-2.5 w-2.5" />
                                  Open Web
                                </span>
                              )}
                            </div>

                            {annotation.note_body.trim() && (
                              <div className="mt-2 rounded-lg bg-[var(--bg-subtle)] px-3 py-2 text-[12.5px] leading-relaxed text-[var(--text-secondary)]">
                                {annotation.note_body}
                              </div>
                            )}
                          </Link>
                        );
                      })}
                    </div>
                  )}
                </section>
              );
            })}
          </div>
        )}
      </div>
    </AppShell>
  );
}
