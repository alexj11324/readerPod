import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  BookOpenText,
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
import { TagPill } from '../components/TagPill';
import { useApi } from '../lib/useApi';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { useToast } from '../lib/toast';
import type { HighlightColor, LibraryItem, NotebookEntry } from '../types/api';

const DOT_COLOR: Record<HighlightColor, string> = {
  yellow: 'bg-[var(--hl-yellow-dot)]',
  blue: 'bg-[var(--hl-blue-dot)]',
  green: 'bg-[var(--hl-green-dot)]',
  pink: 'bg-[var(--hl-pink-dot)]',
  purple: 'bg-[var(--hl-purple-dot)]',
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

  const notebookTopbar = (
    <>
      <div className="flex items-center gap-2">
        <BookOpenText aria-hidden="true" className="h-4 w-4 text-[var(--text-secondary)]" />
        <h1 className="text-[15px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
          Notebook
        </h1>
        {!loading && (
          <span className="inline-flex h-[20px] items-center rounded-md bg-[var(--bg-subtle)] px-1.5 text-[11px] font-medium tabular-nums text-[var(--text-muted)]">
            {totalCount}
          </span>
        )}
      </div>

      <div className="relative w-48 sm:w-60">
        <Search className="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--text-muted)]" />
        <input
          type="search"
          value={filterQuery}
          onChange={(e) => setFilterQuery(e.target.value)}
          placeholder="Filter highlights…"
          aria-label="Filter highlights"
          className="h-[30px] w-full rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] pl-8 pr-2.5 text-[12px] text-[var(--text-primary)] placeholder:text-[var(--text-faint)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors focus:border-[var(--accent-brand)] focus:outline-none"
        />
      </div>
    </>
  );

  return (
    <AppShell
      header={notebookTopbar}
      notebookEntryCount={loading ? undefined : unfilteredNotebookCount}
    >
      <div>
        {loading ? (
          <div className="divide-y divide-[var(--border-hairline)]">
            {[0, 1, 2].map((idx) => (
              <div key={idx} className="space-y-3 py-5">
                <div className="h-4 w-56 animate-pulse rounded bg-[var(--bg-subtle)]" />
                <div className="h-12 w-full animate-pulse rounded bg-[var(--bg-subtle)]" />
              </div>
            ))}
          </div>
        ) : error ? (
          <div className="py-12 text-center text-sm text-[var(--text-secondary)]">
            {error}
          </div>
        ) : groups.length === 0 ? (
          <div className="px-6 py-20 text-center" data-testid="highlights-empty-state">
            <h2 className="text-[16px] font-semibold text-[var(--text-primary)]">
              No Highlights or Notes Yet
            </h2>
            <p className="mx-auto mt-1.5 max-w-sm text-[13px] leading-relaxed text-[var(--text-muted)]">
              Highlights and margin notes you capture across your library will appear here.
            </p>
          </div>
        ) : (
          <div className="divide-y divide-[var(--border-hairline)]">
            {groups.map((group) => {
              const isCollapsed = Boolean(collapsed[group.libraryItemId]);
              const monogram = getDomainMonogram(group.domain);
              const monogramStyle = getDomainMonogramStyle(group.domain);
              const isEditingNote = editingNoteItemId === group.libraryItemId;

              return (
                <section
                  key={group.libraryItemId}
                  data-testid={`highlights-group-${group.libraryItemId}`}
                  className="py-5 first:pt-2"
                >
                  {/* Borderless Article Row Header (Matter style) */}
                  <div className="flex items-center justify-between gap-3">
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
                        className="rounded p-1 text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                      >
                        {isCollapsed ? (
                          <ChevronRight className="h-3.5 w-3.5" />
                        ) : (
                          <ChevronDown className="h-3.5 w-3.5" />
                        )}
                      </button>

                      <span
                        aria-hidden="true"
                        className={[
                          'flex h-[30px] w-[30px] shrink-0 items-center justify-center rounded-lg text-[12px] font-semibold',
                          monogramStyle,
                        ].join(' ')}
                      >
                        {monogram}
                      </span>

                      <div className="min-w-0">
                        <Link
                          to={`/item/${group.libraryItemId}?notebook=1`}
                          className="block truncate text-[14.5px] font-semibold tracking-[-0.012em] text-[var(--text-primary)] hover:underline"
                        >
                          {group.articleTitle}
                        </Link>
                        <div className="mt-0.5 text-[12px] text-[var(--text-muted)]">
                          {group.domain.replace(/^www\./, '')}
                        </div>
                      </div>
                    </div>

                    <div className="flex shrink-0 items-center gap-1.5">
                      <div className="hidden items-center gap-1.5 sm:flex">
                        {group.tags.slice(0, 2).map((tag) => (
                          <TagPill key={tag} tag={tag} size="xs" />
                        ))}
                      </div>
                      {group.articleNote && group.entries.length === 0 && (
                        <span className="inline-flex items-center gap-1 rounded-[5px] bg-[var(--bg-subtle)] px-2 py-0.5 text-[11px] font-medium text-[var(--text-secondary)]">
                          <StickyNote className="h-2.5 w-2.5" />
                          Note
                        </span>
                      )}
                      {group.entries.length > 0 && (
                        <span className="inline-flex items-center gap-1 rounded-[5px] bg-[var(--badge-hl-bg)] px-1.5 py-0.5 text-[11px] font-medium tabular-nums text-[var(--badge-hl-fg)]">
                          <Highlighter className="h-2.5 w-2.5" />
                          {group.entries.length}
                        </span>
                      )}
                    </div>
                  </div>

                  {group.tags.length > 0 && (
                    <div className="mt-2 flex flex-wrap items-center gap-1.5 pl-9 sm:hidden">
                      {group.tags.slice(0, 2).map((tag) => (
                        <TagPill key={tag} tag={tag} size="xs" />
                      ))}
                    </div>
                  )}

                  {/* Expanded Body: Clean Indented Open Editorial Passages (capped measure so controls stay close on wide screens) */}
                  {!isCollapsed && (
                    <div className="mt-3.5 max-w-[780px] space-y-3 pl-9 sm:pl-[54px]">
                      {group.articleNote && (
                        <div
                          data-testid={`highlights-article-note-${group.libraryItemId}`}
                          className="border-l-2 border-[var(--border-strong)] pl-3.5 py-0.5"
                        >
                          <div className="flex items-center justify-between gap-2">
                            <span className="text-[11px] font-medium uppercase tracking-[0.04em] text-[var(--text-faint)]">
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
                                  className="rounded p-1 text-[var(--text-faint)] transition-colors hover:text-[var(--text-primary)]"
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
                                className="rounded p-1 text-[var(--text-faint)] transition-colors hover:text-[var(--text-primary)]"
                              >
                                <Copy className="h-3.5 w-3.5" />
                              </button>
                              <button
                                type="button"
                                onClick={() => void saveArticleNote(group.libraryItemId, '')}
                                aria-label="Delete article note"
                                title="Delete note"
                                className="rounded p-1 text-[var(--text-faint)] transition-colors hover:text-[var(--status-danger-fg)]"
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
                                className="w-full resize-none rounded-lg border border-[var(--border-strong)] bg-[var(--bg-card)] p-2.5 text-sm text-[var(--text-primary)] focus:outline-none"
                              />
                              <div className="flex justify-end gap-2">
                                <button
                                  type="button"
                                  onClick={() => setEditingNoteItemId(null)}
                                  className="rounded-md px-3 py-1 text-xs font-medium text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                                >
                                  Cancel
                                </button>
                                <button
                                  type="button"
                                  onClick={() => void saveArticleNote(group.libraryItemId, noteDraft)}
                                  className="inline-flex items-center gap-1 rounded-md bg-[var(--accent-brand)] px-3 py-1 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)]"
                                >
                                  <Check className="h-3 w-3" />
                                  Save
                                </button>
                              </div>
                            </div>
                          ) : (
                            <p className="mt-1 text-[13.5px] leading-relaxed text-[var(--text-secondary)]">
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
                            className="-mx-2.5 block rounded-lg px-2.5 py-2 transition-colors hover:bg-[var(--bg-hover)]"
                          >
                            <div className="flex items-start gap-2.5">
                              <span
                                aria-hidden="true"
                                className={[
                                  'mt-2 h-1.5 w-1.5 shrink-0 rounded-full',
                                  DOT_COLOR[annotation.color] || DOT_COLOR.yellow,
                                ].join(' ')}
                              />
                              <div className="min-w-0 flex-1">
                                <div className="flex items-start justify-between gap-3">
                                  <p className="max-w-[74ch] font-editorial text-[15px] leading-[1.6] text-[var(--text-primary)]">
                                    “{annotation.quoted_text}”
                                  </p>
                                  {isOpenWeb && (
                                    <span
                                      data-testid={`highlight-open-web-badge-${annotation.id}`}
                                      className="inline-flex shrink-0 items-center gap-1 rounded-[5px] bg-[var(--bg-subtle)] px-2 py-0.5 text-[10.5px] font-medium text-[var(--text-muted)]"
                                    >
                                      <Globe className="h-2.5 w-2.5" />
                                      Open Web
                                    </span>
                                  )}
                                </div>

                                {annotation.note_body.trim() && (
                                  <p className="mt-1.5 text-[13px] leading-relaxed text-[var(--text-secondary)]">
                                    {annotation.note_body}
                                  </p>
                                )}
                              </div>
                            </div>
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
