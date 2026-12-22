import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useNavigate, useParams, useSearchParams } from 'react-router-dom';
import {
  Archive,
  ArchiveRestore,
  ChevronLeft,
  ExternalLink,
  NotebookPen,
  PanelLeft,
  PanelLeftClose,
  Star,
  Type,
} from 'lucide-react';
import { AppSidebar } from '../components/AppSidebar';
import { BlockRenderer } from '../components/BlockRenderer';
import { HighlightEditPopover } from '../components/HighlightEditPopover';
import { NotebookDrawer } from '../components/NotebookDrawer';
import { SaveUrlModal } from '../components/SaveUrlModal';
import { SelectionToolbar } from '../components/SelectionToolbar';
import { TypographyPopover } from '../components/TypographyPopover';
import { useApi } from '../lib/useApi';
import {
  estimateReadingMinutes,
  exportNotebookMarkdown,
  formatPublishDate,
} from '../lib/format';
import { sanitizeLinkHref } from '../lib/highlightRenderer';
import { isEditableTarget, useSidebar } from '../lib/sidebar';
import { useTheme } from '../lib/theme';
import { useToast } from '../lib/toast';
import { computeSelectionAnchor, type SelectionAnchor } from '../lib/utf16';
import type {
  Annotation,
  ArticleContentPayload,
  HighlightColor,
  LibraryItem,
  PresentationStyle,
} from '../types/api';

async function copyTextToClipboard(text: string): Promise<boolean> {
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // fallback below
  }
  try {
    const textarea = document.createElement('textarea');
    textarea.value = text;
    textarea.style.position = 'fixed';
    textarea.style.opacity = '0';
    document.body.appendChild(textarea);
    textarea.select();
    document.execCommand('copy');
    document.body.removeChild(textarea);
    return true;
  } catch {
    return false;
  }
}

function generateUuid(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = (Math.random() * 16) | 0;
    const v = c === 'x' ? r : (r & 0x3) | 0x8;
    return v.toString(16);
  });
}

/**
 * ReaderPod Editorial Web Reader (`/item/:id`):
 * - Substack-inspired sticky top reader bar with thin reading progress indicator
 * - Craft-inspired elevated paper card on `#F3F3F5` / `#0B0B0D` grouped canvas
 * - Superhuman-inspired multi-color adaptive Selection Pill (4 colors + Underline + Note + Copy)
 * - ReaderPod `NotebookView.swift`-aligned docked Notebook card (`xl:`) / slide-over drawer
 */
export function ReaderPage() {
  const { id: itemId } = useParams<{ id: string }>();
  const [searchParams, setSearchParams] = useSearchParams();
  const navigate = useNavigate();
  const api = useApi();
  const { readerSettings } = useTheme();
  const { showToast } = useToast();
  const { queueUnreadCount, setQueueUnreadCount } = useSidebar();

  const articleRef = useRef<HTMLDivElement>(null);

  const [item, setItem] = useState<LibraryItem | null>(null);
  const [content, setContent] = useState<ArticleContentPayload | null>(null);
  const [annotations, setAnnotations] = useState<Annotation[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [scrollProgress, setScrollProgress] = useState(0);
  const [desktopSidebarOpen, setDesktopSidebarOpen] = useState(false);
  const [mobileSidebarOpen, setMobileSidebarOpen] = useState(false);
  const [saveModalOpen, setSaveModalOpen] = useState(false);
  const [notebookOpen, setNotebookOpen] = useState(
    () => searchParams.get('notebook') === '1',
  );
  const [typographyOpen, setTypographyOpen] = useState(false);
  const [focusedAnnotationId, setFocusedAnnotationId] = useState<string | null>(null);
  const [flashingAnnotationId, setFlashingAnnotationId] = useState<string | null>(null);

  const [selectionAnchor, setSelectionAnchor] = useState<SelectionAnchor | null>(null);
  const [editingHighlight, setEditingHighlight] = useState<{
    annotation: Annotation;
    rect: { top: number; left: number; width: number; bottom: number };
  } | null>(null);

  const loadArticle = useCallback(async () => {
    if (!itemId) return;
    setLoading(true);
    setError(null);
    try {
      const [itemRes, contentRes, annRes] = await Promise.all([
        api.getLibraryItem(itemId),
        api.getArticleContent(itemId),
        api.listItemAnnotations(itemId).catch(() => ({ items: [] })),
      ]);
      setItem(itemRes);
      setContent(contentRes);
      setAnnotations(annRes.items || []);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to load article.');
    } finally {
      setLoading(false);
    }
  }, [api, itemId]);

  useEffect(() => {
    void loadArticle();
  }, [loadArticle]);

  // Reading progress indicator along top bar bottom edge
  useEffect(() => {
    const updateProgress = () => {
      const maxScroll = document.documentElement.scrollHeight - window.innerHeight;
      if (maxScroll <= 0) {
        setScrollProgress(0);
        return;
      }
      setScrollProgress(Math.max(0, Math.min(1, window.scrollY / maxScroll)));
    };
    updateProgress();
    window.addEventListener('scroll', updateProgress, { passive: true });
    window.addEventListener('resize', updateProgress, { passive: true });
    return () => {
      window.removeEventListener('scroll', updateProgress);
      window.removeEventListener('resize', updateProgress);
    };
  }, [content]);

  const triggerHighlightFlash = useCallback((annotationId: string, locatorId?: string) => {
    const markEl = document.querySelector<HTMLElement>(
      `[data-highlight-id="${CSS.escape(annotationId)}"]`,
    );
    const blockEl =
      !markEl && locatorId
        ? document.querySelector<HTMLElement>(
            `[data-locator-id="${CSS.escape(locatorId)}"]`,
          )
        : null;
    const target = markEl || blockEl;
    if (target) {
      target.scrollIntoView({ behavior: 'smooth', block: 'center' });
    }
    setFlashingAnnotationId(annotationId);
    window.setTimeout(() => {
      setFlashingAnnotationId((cur) => (cur === annotationId ? null : cur));
    }, 1200);
  }, []);

  const deepLinkedRef = useRef<string | null>(null);
  useEffect(() => {
    const highlightParam = searchParams.get('highlight');
    if (!highlightParam || loading || !content || deepLinkedRef.current === highlightParam) {
      return;
    }
    const targetAnn = annotations.find((a) => a.id === highlightParam);
    if (!targetAnn) return;
    deepLinkedRef.current = highlightParam;
    const timer = window.setTimeout(() => {
      triggerHighlightFlash(targetAnn.id, targetAnn.start_locator_id);
    }, 80);
    return () => window.clearTimeout(timer);
  }, [searchParams, loading, content, annotations, triggerHighlightFlash]);

  const syncSelectionToolbar = useCallback(() => {
    if (!articleRef.current || !content) return;
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed) {
      setSelectionAnchor(null);
      return;
    }
    const anchor = computeSelectionAnchor(sel, articleRef.current, content.blocks);
    if (anchor) {
      setEditingHighlight(null);
      setTypographyOpen(false);
      setSelectionAnchor(anchor);
    } else {
      setSelectionAnchor(null);
    }
  }, [content]);

  useEffect(() => {
    const onMouseUp = () => {
      window.requestAnimationFrame(syncSelectionToolbar);
    };
    const onKeyUp = (e: KeyboardEvent) => {
      if (e.shiftKey) {
        window.requestAnimationFrame(syncSelectionToolbar);
      }
    };
    const onMouseDown = () => {
      setEditingHighlight(null);
      setTypographyOpen(false);
    };
    document.addEventListener('mouseup', onMouseUp);
    document.addEventListener('keyup', onKeyUp);
    document.addEventListener('mousedown', onMouseDown);
    return () => {
      document.removeEventListener('mouseup', onMouseUp);
      document.removeEventListener('keyup', onKeyUp);
      document.removeEventListener('mousedown', onMouseDown);
    };
  }, [syncSelectionToolbar]);

  const createHighlightFromAnchor = useCallback(
    async (
      anchor: SelectionAnchor,
      options: { color?: HighlightColor; style?: PresentationStyle; openNoteEditor?: boolean } = {},
    ) => {
      if (!item || !content) return;
      const color: HighlightColor = options.color ?? 'yellow';
      const presentationStyle: PresentationStyle = options.style ?? 'highlight';
      const openNoteEditor = Boolean(options.openNoteEditor);

      const newId = generateUuid();
      const nowIso = new Date().toISOString();
      const optimistic: Annotation = {
        id: newId,
        library_item_id: item.id,
        article_id: item.article_id,
        content_version: content.content_version,
        kind: 'highlight',
        start_locator_id: anchor.start_locator_id,
        end_locator_id: anchor.end_locator_id,
        start_offset: anchor.start_offset,
        end_offset: anchor.end_offset,
        quoted_text: anchor.quoted_text,
        note_body: '',
        color,
        view_language: content.detected_language || item.article.detected_language || 'en',
        view_mode: 'original',
        prefix_context: anchor.prefix_context,
        suffix_context: anchor.suffix_context,
        track: 'original',
        presentation_style: presentationStyle,
        source_context: 'reader',
        web_selector: anchor.web_selector,
        created_at: nowIso,
        updated_at: nowIso,
      };

      setAnnotations((prev) => [...prev, optimistic]);
      setSelectionAnchor(null);
      window.getSelection()?.removeAllRanges();

      if (openNoteEditor) {
        setNotebookOpen(true);
        setFocusedAnnotationId(newId);
      }

      try {
        const persisted = await api.createItemAnnotation(item.id, {
          id: newId,
          kind: 'highlight',
          content_version: content.content_version,
          start_locator_id: anchor.start_locator_id,
          end_locator_id: anchor.end_locator_id,
          start_offset: anchor.start_offset,
          end_offset: anchor.end_offset,
          quoted_text: anchor.quoted_text,
          note_body: '',
          color,
          view_language: optimistic.view_language,
          view_mode: 'original',
          prefix_context: anchor.prefix_context,
          suffix_context: anchor.suffix_context,
          track: 'original',
          presentation_style: presentationStyle,
          source_context: 'reader',
          web_selector: anchor.web_selector,
        });
        setAnnotations((prev) =>
          prev.map((a) => (a.id === newId ? persisted : a)),
        );
        if (!openNoteEditor) {
          showToast(presentationStyle === 'underline' ? 'Underlined' : 'Highlighted');
        }
      } catch {
        setAnnotations((prev) => prev.filter((a) => a.id !== newId));
        showToast('Could not save highlight');
      }
    },
    [api, content, item, showToast],
  );

  const handleToggleArchive = useCallback(async () => {
    if (!item) return;
    const nextState = item.state === 'archive' ? 'queue' : 'archive';
    const prev = item;
    setItem({ ...item, state: nextState });
    try {
      const updated = await api.updateLibraryItem(item.id, { state: nextState });
      setItem(updated);
      showToast(nextState === 'archive' ? 'Archived' : 'Moved to Queue');
    } catch {
      setItem(prev);
      showToast('Could not update archive status');
    }
  }, [api, item, showToast]);

  const handleToggleFavorite = useCallback(async () => {
    if (!item) return;
    const nextFav = !item.is_favorite;
    const prev = item;
    setItem({ ...item, is_favorite: nextFav });
    try {
      const updated = await api.updateLibraryItem(item.id, { is_favorite: nextFav });
      setItem(updated);
      showToast(nextFav ? 'Added to Favorites' : 'Removed from Favorites');
    } catch {
      setItem(prev);
      showToast('Could not update favorite');
    }
  }, [api, item, showToast]);

  const toggleReaderSidebar = useCallback(() => {
    if (typeof window !== 'undefined' && window.innerWidth < 1024) {
      setMobileSidebarOpen((v) => !v);
    } else {
      setDesktopSidebarOpen((v) => !v);
    }
  }, []);

  // Keyboard shortcuts: [ sidebar, / & Cmd/Ctrl+K search, H highlight, U underline, N highlight + note, E archive, Esc dismiss
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.defaultPrevented) return;
      if (isEditableTarget(e.target)) {
        if (e.key === 'Escape' && e.target instanceof HTMLElement) {
          e.target.blur();
        }
        return;
      }

      if ((e.metaKey || e.ctrlKey) && !e.altKey && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        navigate('/search', { state: { focusSearch: true } });
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;

      if (e.key === 'Escape') {
        if (selectionAnchor) {
          setSelectionAnchor(null);
          window.getSelection()?.removeAllRanges();
        } else if (editingHighlight) {
          setEditingHighlight(null);
        } else if (typographyOpen) {
          setTypographyOpen(false);
        } else if (mobileSidebarOpen) {
          setMobileSidebarOpen(false);
        } else if (notebookOpen) {
          setNotebookOpen(false);
        }
        return;
      }

      if (e.key === '[') {
        e.preventDefault();
        toggleReaderSidebar();
        return;
      }

      if (e.key === '/') {
        e.preventDefault();
        navigate('/search', { state: { focusSearch: true } });
        return;
      }

      const lower = e.key.toLowerCase();
      if (lower === 'h' && selectionAnchor) {
        e.preventDefault();
        void createHighlightFromAnchor(selectionAnchor, { color: 'yellow', style: 'highlight' });
      } else if (lower === 'u' && selectionAnchor) {
        e.preventDefault();
        void createHighlightFromAnchor(selectionAnchor, { color: 'blue', style: 'underline' });
      } else if (lower === 'n' && selectionAnchor) {
        e.preventDefault();
        void createHighlightFromAnchor(selectionAnchor, {
          color: 'yellow',
          style: 'highlight',
          openNoteEditor: true,
        });
      } else if (lower === 'e') {
        e.preventDefault();
        void handleToggleArchive();
      }
    };

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [
    selectionAnchor,
    editingHighlight,
    typographyOpen,
    mobileSidebarOpen,
    notebookOpen,
    navigate,
    toggleReaderSidebar,
    createHighlightFromAnchor,
    handleToggleArchive,
  ]);

  async function handleSaveArticleNote(note: string) {
    if (!item) return;
    const updated = await api.updateLibraryItem(item.id, { note });
    setItem(updated);
    showToast('Article note saved');
  }

  async function handleSaveAnnotationNote(annotationId: string, noteBody: string) {
    if (!item) return;
    const previous = annotations;
    setAnnotations((prev) =>
      prev.map((a) =>
        a.id === annotationId
          ? { ...a, note_body: noteBody, updated_at: new Date().toISOString() }
          : a,
      ),
    );
    try {
      const updated = await api.updateItemAnnotation(item.id, annotationId, {
        note_body: noteBody,
      });
      setAnnotations((prev) => prev.map((a) => (a.id === annotationId ? updated : a)));
      showToast(noteBody ? 'Note saved' : 'Note deleted');
    } catch {
      setAnnotations(previous);
      showToast('Could not save note');
    }
  }

  async function handleChangeHighlightColor(annotation: Annotation, color: HighlightColor) {
    if (!item) return;
    const previous = annotations;
    setAnnotations((prev) =>
      prev.map((a) => (a.id === annotation.id ? { ...a, color } : a)),
    );
    setEditingHighlight((cur) =>
      cur && cur.annotation.id === annotation.id
        ? { ...cur, annotation: { ...cur.annotation, color } }
        : cur,
    );
    try {
      const updated = await api.updateItemAnnotation(item.id, annotation.id, { color });
      setAnnotations((prev) => prev.map((a) => (a.id === annotation.id ? updated : a)));
    } catch {
      setAnnotations(previous);
      showToast('Could not change highlight color');
    }
  }

  async function handleToggleHighlightStyle(
    annotation: Annotation,
    presentationStyle: PresentationStyle,
  ) {
    if (!item) return;
    const previous = annotations;
    setAnnotations((prev) =>
      prev.map((a) =>
        a.id === annotation.id ? { ...a, presentation_style: presentationStyle } : a,
      ),
    );
    setEditingHighlight((cur) =>
      cur && cur.annotation.id === annotation.id
        ? { ...cur, annotation: { ...cur.annotation, presentation_style: presentationStyle } }
        : cur,
    );
    try {
      const updated = await api.updateItemAnnotation(item.id, annotation.id, {
        presentation_style: presentationStyle,
      });
      setAnnotations((prev) => prev.map((a) => (a.id === annotation.id ? updated : a)));
    } catch {
      setAnnotations(previous);
      showToast('Could not change highlight style');
    }
  }

  async function handleDeleteAnnotation(annotationId: string) {
    if (!item) return;
    const previous = annotations;
    setAnnotations((prev) => prev.filter((a) => a.id !== annotationId));
    setEditingHighlight((cur) => (cur?.annotation.id === annotationId ? null : cur));
    try {
      await api.deleteItemAnnotation(item.id, annotationId);
      showToast('Highlight removed');
    } catch {
      setAnnotations(previous);
      showToast('Could not delete highlight');
    }
  }

  async function handleExportMarkdown() {
    if (!item) return;
    const md = exportNotebookMarkdown(item, annotations);
    await copyTextToClipboard(md);
    showToast('Notebook copied as Markdown');
  }

  function toggleNotebook() {
    const next = !notebookOpen;
    setNotebookOpen(next);
    const nextParams = new URLSearchParams(searchParams);
    if (next) nextParams.set('notebook', '1');
    else nextParams.delete('notebook');
    setSearchParams(nextParams, { replace: true });
  }

  const fontClass = useMemo(() => {
    if (readerSettings.fontFamily === 'sans') return 'font-ui';
    if (readerSettings.fontFamily === 'mono') return 'font-code';
    return 'font-editorial';
  }, [readerSettings.fontFamily]);

  const surfaceClass =
    readerSettings.surface === 'sepia'
      ? 'reader-surface-sepia'
      : readerSettings.surface === 'light'
        ? 'reader-surface-paper'
        : '';

  if (loading) {
    return (
      <div className="min-h-screen bg-[var(--reader-canvas)] px-4 py-12">
        <div className="rp-card mx-auto max-w-[740px] space-y-5 p-10">
          <div className="h-3 w-28 animate-pulse rounded bg-[var(--bg-control)]" />
          <div className="h-10 w-4/5 animate-pulse rounded bg-[var(--bg-control)]" />
          <div className="h-4 w-1/2 animate-pulse rounded bg-[var(--bg-control)]" />
          <div className="mt-10 space-y-3">
            {[0, 1, 2, 3, 4].map((n) => (
              <div key={n} className="h-4 w-full animate-pulse rounded bg-[var(--bg-control)]" />
            ))}
          </div>
        </div>
      </div>
    );
  }

  if (error || !item || !content) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[var(--reader-canvas)] p-6">
        <div className="rp-card max-w-md p-7 text-center shadow-sm">
          <p className="text-sm font-semibold text-[var(--text-primary)]">
            {error || 'Article not found.'}
          </p>
          <button
            type="button"
            onClick={() => navigate('/queue')}
            className="mt-4 rounded-full bg-[var(--text-primary)] px-4 py-2 text-xs font-semibold text-[var(--bg-card)]"
          >
            Back to Queue
          </button>
        </div>
      </div>
    );
  }

  const readingMinutes = estimateReadingMinutes(item.article);
  const publishDate = formatPublishDate(item.article.published_at);
  const publisher = item.article.source_domain.replace(/^www\./, '');

  return (
    <div
      className={[
        'flex min-h-screen bg-[var(--reader-canvas)] text-[var(--reader-ink)] transition-colors',
        surfaceClass,
      ].join(' ')}
    >
      {/* Left Sidebar (defaults collapsed in Reader for distraction-free reading, 1-click / `[` toggle) */}
      <AppSidebar
        desktopOpen={desktopSidebarOpen}
        mobileOpen={mobileSidebarOpen}
        queueUnreadCount={queueUnreadCount}
        onCollapseDesktop={() => setDesktopSidebarOpen(false)}
        onCloseMobile={() => setMobileSidebarOpen(false)}
        onSaveUrl={() => setSaveModalOpen(true)}
      />

      <div className="flex min-w-0 flex-1 flex-col">
        {/* Clean Horizontal Sticky Top Reader Utility Bar */}
        <header className="sticky top-0 z-30 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] backdrop-blur-md">
          <div className="mx-auto flex h-14 max-w-[1180px] items-center justify-between gap-3 px-4 sm:px-6">
            {/* Left: Sidebar Toggle + Back to Queue */}
            <div className="flex shrink-0 items-center gap-1.5">
              <button
                type="button"
                onClick={toggleReaderSidebar}
                aria-label={
                  desktopSidebarOpen || mobileSidebarOpen ? 'Hide sidebar' : 'Show sidebar'
                }
                aria-pressed={desktopSidebarOpen || mobileSidebarOpen}
                title="Toggle sidebar ([)"
                data-testid="reader-sidebar-toggle"
                className={[
                  'flex h-8 w-8 items-center justify-center rounded-lg transition-colors',
                  desktopSidebarOpen || mobileSidebarOpen
                    ? 'bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                    : 'text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
                ].join(' ')}
              >
                {desktopSidebarOpen || mobileSidebarOpen ? (
                  <PanelLeftClose className="h-4 w-4" />
                ) : (
                  <PanelLeft className="h-4 w-4" />
                )}
              </button>

              <span aria-hidden="true" className="h-4 w-px bg-[var(--border-hairline)]" />

              <button
                type="button"
                onClick={() => navigate('/queue')}
                aria-label="Back to Queue"
                data-testid="reader-back"
                className="inline-flex shrink-0 items-center gap-1 rounded-full px-2 py-1.5 text-xs font-semibold text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
              >
                <ChevronLeft className="h-4 w-4" />
                <span>Queue</span>
              </button>
            </div>

          {/* Center: Compact article title + publisher */}
          <div className="hidden min-w-0 flex-1 text-center md:block">
            <div className="truncate text-xs font-semibold text-[var(--text-primary)]">
              {item.article.title}
            </div>
            <div className="truncate text-[11px] text-[var(--text-muted)]">
              {publisher}
            </div>
          </div>

          {/* Right: Reader Actions + Typography + Notebook */}
          <div className="flex shrink-0 items-center gap-1">
            <button
              type="button"
              onClick={() => void handleToggleArchive()}
              aria-label={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
              title={item.state === 'archive' ? 'Move to Queue (E)' : 'Archive (E)'}
              data-testid="reader-archive"
              className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              {item.state === 'archive' ? (
                <ArchiveRestore className="h-4 w-4" />
              ) : (
                <Archive className="h-4 w-4" />
              )}
            </button>

            <button
              type="button"
              onClick={() => void handleToggleFavorite()}
              aria-label={item.is_favorite ? 'Remove favorite' : 'Favorite'}
              title={item.is_favorite ? 'Unfavorite' : 'Favorite'}
              data-testid="reader-favorite"
              className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <Star
                className={[
                  'h-4 w-4',
                  item.is_favorite ? 'fill-amber-400 text-amber-400' : '',
                ].join(' ')}
              />
            </button>

            {sanitizeLinkHref(item.article.canonical_url) && (
              <a
                href={sanitizeLinkHref(item.article.canonical_url)!}
                target="_blank"
                rel="noopener noreferrer"
                aria-label="Open original article"
                title="Open original"
                className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
              >
                <ExternalLink className="h-4 w-4" />
              </a>
            )}

            <div className="relative">
              <button
                type="button"
                onMouseDown={(e) => e.stopPropagation()}
                onClick={() => setTypographyOpen((v) => !v)}
                aria-label="Typography settings"
                aria-expanded={typographyOpen}
                title="Typography (Aa)"
                data-testid="reader-typography-toggle"
                className={[
                  'flex h-8 w-8 items-center justify-center rounded-full transition-colors',
                  typographyOpen
                    ? 'bg-[var(--accent-link-bg)] text-[var(--accent-link)]'
                    : 'text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
                ].join(' ')}
              >
                <Type className="h-4 w-4" />
              </button>
              <TypographyPopover open={typographyOpen} />
            </div>

            <button
              type="button"
              onClick={toggleNotebook}
              aria-label="Toggle Notebook"
              aria-pressed={notebookOpen}
              data-testid="reader-top-notebook-toggle"
              className={[
                'ml-1 inline-flex h-8 items-center gap-1.5 rounded-full px-3 text-xs font-semibold transition-colors',
                notebookOpen
                  ? 'bg-[var(--accent-link)] text-white'
                  : 'border border-[var(--border-hairline)] bg-[var(--bg-card)] text-[var(--text-primary)] hover:bg-[var(--bg-hover)]',
              ].join(' ')}
            >
              <NotebookPen className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">Notebook</span>
              {annotations.length > 0 && (
                <span
                  className={[
                    'rounded-full px-1.5 py-0.5 text-[10.5px] font-bold tabular-nums leading-none',
                    notebookOpen
                      ? 'bg-white/20 text-white'
                      : 'bg-[var(--badge-hl-bg)] text-[var(--badge-hl-fg)]',
                  ].join(' ')}
                >
                  {annotations.length}
                </span>
              )}
            </button>
          </div>
        </div>

        {/* Thin reading progress bar along bottom edge */}
        <div className="h-[2px] w-full bg-transparent">
          <div
            className="h-full bg-[var(--accent-link)] transition-[width] duration-150"
            style={{ width: `${Math.round(scrollProgress * 100)}%` }}
          />
        </div>
      </header>

      {/* Main Workspace: Elevated Paper Card + Docked Notebook Card */}
      <div className="mx-auto flex w-full max-w-[1180px] items-start justify-center gap-6 px-3 pb-24 pt-5 sm:px-6 sm:pt-8">
        {/* Elevated Editorial Paper Sheet */}
        <article
          ref={articleRef}
          data-testid="editorial-article"
          className="min-w-0 w-full max-w-[740px] flex-1 rounded-2xl border border-[var(--border-hairline)] bg-[var(--reader-paper)] px-6 py-9 shadow-xs sm:px-14 sm:py-13"
        >
          {/* Editorial Masthead */}
          <header className="mb-8 border-b border-[var(--border-hairline)] pb-6">
            <div className="text-[11.5px] font-semibold uppercase tracking-[0.09em] text-[var(--accent-link)]">
              {publisher}
            </div>

            <h1 className="mt-2.5 font-editorial text-[30px] font-bold leading-[1.15] tracking-[-0.025em] text-[var(--reader-ink)] sm:text-[38px]">
              {item.article.title}
            </h1>

            <div className="mt-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-[13.5px] text-[var(--reader-muted)]">
              {item.article.authors.length > 0 && (
                <>
                  <span className="font-medium text-[var(--text-secondary)]">
                    {item.article.authors.join(', ')}
                  </span>
                  <span aria-hidden="true">·</span>
                </>
              )}
              <span>{readingMinutes} min read</span>
              {publishDate && (
                <>
                  <span aria-hidden="true">·</span>
                  <span>{publishDate}</span>
                </>
              )}
            </div>
          </header>

          {/* Canonical Blocks */}
          <div
            className={fontClass}
            style={{
              fontSize: `${readerSettings.fontSize}px`,
              lineHeight: readerSettings.lineHeight,
            }}
          >
            <BlockRenderer
              blocks={content.blocks}
              annotations={annotations}
              locatorAliases={content.sidecar?.locator_aliases}
              flashingAnnotationId={flashingAnnotationId}
              onHighlightClick={(annotation, rect) => {
                setSelectionAnchor(null);
                setEditingHighlight({
                  annotation,
                  rect: {
                    top: rect.top,
                    left: rect.left,
                    width: rect.width,
                    bottom: rect.bottom,
                  },
                });
              }}
            />
          </div>
        </article>

        {/* Docked Notebook Card (wide desktop) / Slide-over Drawer (narrow) */}
        <NotebookDrawer
          open={notebookOpen}
          item={item}
          blocks={content.blocks}
          annotations={annotations}
          focusedAnnotationId={focusedAnnotationId}
          onClose={() => {
            setNotebookOpen(false);
            setFocusedAnnotationId(null);
          }}
          onExportMarkdown={() => void handleExportMarkdown()}
          onSaveArticleNote={handleSaveArticleNote}
          onSaveAnnotationNote={handleSaveAnnotationNote}
          onDeleteAnnotation={handleDeleteAnnotation}
          onCopyText={async (text, label) => {
            await copyTextToClipboard(text);
            showToast(label);
          }}
          onJumpToAnnotation={(ann) => triggerHighlightFlash(ann.id, ann.start_locator_id)}
        />
      </div>

      {/* Multi-Color ReaderPod Selection Pill */}
      {selectionAnchor && (
        <SelectionToolbar
          rect={selectionAnchor.rect}
          onHighlight={(color, style) =>
            void createHighlightFromAnchor(selectionAnchor, { color, style })
          }
          onAddNote={() =>
            void createHighlightFromAnchor(selectionAnchor, {
              color: 'yellow',
              style: 'highlight',
              openNoteEditor: true,
            })
          }
          onCopyQuote={async () => {
            await copyTextToClipboard(selectionAnchor.quoted_text);
            setSelectionAnchor(null);
            window.getSelection()?.removeAllRanges();
            showToast('Quote copied');
          }}
        />
      )}

      {/* Existing Highlight Click-to-Edit Popover */}
      {editingHighlight && (
        <HighlightEditPopover
          annotation={editingHighlight.annotation}
          rect={editingHighlight.rect}
          onEditNote={(ann) => {
            setEditingHighlight(null);
            setNotebookOpen(true);
            setFocusedAnnotationId(ann.id);
          }}
          onChangeColor={(ann, color) => void handleChangeHighlightColor(ann, color)}
          onToggleStyle={(ann, style) => void handleToggleHighlightStyle(ann, style)}
          onCopy={async (ann) => {
            await copyTextToClipboard(ann.quoted_text);
            setEditingHighlight(null);
            showToast('Quote copied');
          }}
          onDelete={(ann) => void handleDeleteAnnotation(ann.id)}
        />
      )}
      </div>

      <SaveUrlModal
        open={saveModalOpen}
        onClose={() => setSaveModalOpen(false)}
        onSaved={(_savedItem, deduplicated) => {
          showToast(deduplicated ? 'Already in your library' : 'Saved to Queue');
          if (!deduplicated && typeof queueUnreadCount === 'number') {
            setQueueUnreadCount(queueUnreadCount + 1);
          }
        }}
      />
    </div>
  );
}
