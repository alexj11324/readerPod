import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLocation, useNavigate, useParams, useSearchParams } from 'react-router-dom';
import {
  Archive,
  ArchiveRestore,
  Bookmark,
  CheckCircle2,
  ChevronLeft,
  Circle,
  ExternalLink,
  Loader2,
  NotebookPen,
  PanelLeft,
  PanelLeftClose,
  Plus,
  RefreshCw,
  Share2,
  Star,
  Type,
} from 'lucide-react';
import { AppSidebar } from '../components/AppSidebar';
import { BlockRenderer } from '../components/BlockRenderer';
import { HighlightEditPopover } from '../components/HighlightEditPopover';
import { NotebookDrawer } from '../components/NotebookDrawer';
import { SaveUrlModal } from '../components/SaveUrlModal';
import { SelectionToolbar } from '../components/SelectionToolbar';
import { TagPickerPopover } from '../components/TagPickerPopover';
import { TagPill } from '../components/TagPill';
import { TypographyPopover } from '../components/TypographyPopover';
import { useApi } from '../lib/useApi';
import {
  estimateReadingMinutes,
  exportNotebookMarkdown,
  formatPublishDate,
} from '../lib/format';
import { sanitizeHttpUrl } from '../lib/highlightRenderer';
import { computeNotebookEntryCount, isEditableTarget, useSidebar } from '../lib/sidebar';
import { useTheme } from '../lib/theme';
import { useToast } from '../lib/toast';
import { computeSelectionAnchor, type SelectionAnchor } from '../lib/utf16';
import type {
  Annotation,
  ArticleContentPayload,
  ContentBlock,
  DiscoverCard,
  HighlightColor,
  LibraryItem,
  PresentationStyle,
  WebExtractResponse,
} from '../types/api';

const DISCOVER_PREVIEW_STORAGE_KEY = 'readerpod.discoverPreview';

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

function readStoredDiscoverCard(targetUrl: string): DiscoverCard | null {
  if (typeof window === 'undefined') return null;
  try {
    const raw = sessionStorage.getItem(DISCOVER_PREVIEW_STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as DiscoverCard;
    if (!parsed || typeof parsed.canonical_url !== 'string') return null;
    if (!targetUrl || parsed.canonical_url === targetUrl) return parsed;
    return null;
  } catch {
    return null;
  }
}

function normalizePreviewBlocks(blocks: ContentBlock[] | undefined): ContentBlock[] {
  if (!Array.isArray(blocks)) return [];
  return blocks.map((block, idx) => ({
    ...block,
    locator_id: block.locator_id || `preview_blk_${idx}`,
    position: typeof block.position === 'number' ? block.position : idx,
    plain_text: typeof block.plain_text === 'string' ? block.plain_text : '',
  }));
}

function extractDomain(rawUrl: string): string {
  try {
    return new URL(rawUrl).hostname.replace(/^www\./, '');
  } catch {
    return '';
  }
}

export interface ReaderPageProps {
  mode?: 'library' | 'discover-preview';
}

/**
 * ReaderPod Editorial Web Reader (`/item/:id`, `/article/:id`, and `/discover/read`):
 * - Pure un-boxed full-height reading canvas (`#FFFFFF` Light / `#0B0B0D` Dark) with `max-w-[680px]` measure
 * - Clean horizontal top utility bar with left sidebar toggle, back navigation, Share, Typography, and Notebook
 * - Supports instant Discover preview via `POST /v1/extract` with `Save to Queue` seamlessly unlocking Highlights & Notebook
 * - Seamless full-height docked right `Notebook` column (`border-l`) on desktop
 * - ReaderPod `ADR-0047` 4-color + dotted-underline highlights
 */
export function ReaderPage({ mode = 'library' }: ReaderPageProps = {}) {
  const isDiscoverPreview = mode === 'discover-preview';
  const { id: itemId } = useParams<{ id: string }>();
  const location = useLocation();
  const [searchParams, setSearchParams] = useSearchParams();
  const navigate = useNavigate();
  const api = useApi();
  const { readerSettings } = useTheme();
  const { showToast } = useToast();
  const {
    queueUnreadCount,
    setQueueUnreadCount,
    notebookEntryCount,
    setNotebookEntryCount,
  } = useSidebar();

  // Populate shared sidebar Queue & Notebook badges on direct entry into ReaderPage
  useEffect(() => {
    if (queueUnreadCount !== null && notebookEntryCount !== null) return;
    const needsQueue = queueUnreadCount === null;
    const needsNotebook = notebookEntryCount === null;
    let active = true;
    Promise.all([
      needsQueue
        ? api.listLibraryItems({ state: 'queue', limit: 100 }).catch(() => null)
        : Promise.resolve(null),
      needsNotebook
        ? api.listLibraryItems({ limit: 100 }).catch(() => null)
        : Promise.resolve(null),
      needsNotebook
        ? api.listAllNotebookAnnotations({ maxPages: 3 }).catch(() => null)
        : Promise.resolve(null),
    ]).then(([queueRes, allLibRes, nbRes]) => {
      if (!active) return;
      if (needsQueue && queueRes) {
        setQueueUnreadCount(
          (queueRes.items || []).filter(
            (i) => i.state === 'queue' && !i.is_completed && i.progress_ratio < 0.95,
          ).length,
        );
      }
      if (needsNotebook && nbRes) {
        setNotebookEntryCount(computeNotebookEntryCount(allLibRes?.items || [], nbRes.items || []));
      }
    });
    return () => {
      active = false;
    };
  }, [api, queueUnreadCount, notebookEntryCount, setQueueUnreadCount, setNotebookEntryCount]);

  const articleRef = useRef<HTMLDivElement>(null);
  const loadSeqRef = useRef(0);

  const urlParam = (searchParams.get('url') || '').trim();
  const stateCard = (location.state as { discoverCard?: DiscoverCard } | null)?.discoverCard ?? null;
  const discoverCard = useMemo<DiscoverCard | null>(() => {
    if (!isDiscoverPreview) return null;
    if (stateCard && (!urlParam || stateCard.canonical_url === urlParam)) return stateCard;
    return readStoredDiscoverCard(urlParam);
  }, [isDiscoverPreview, stateCard, urlParam]);

  const rawPreviewTargetUrl = urlParam || discoverCard?.canonical_url || '';
  const previewTargetUrl = sanitizeHttpUrl(rawPreviewTargetUrl) || '';

  // Library reader state
  const [item, setItem] = useState<LibraryItem | null>(null);
  const [content, setContent] = useState<ArticleContentPayload | null>(null);
  const [annotations, setAnnotations] = useState<Annotation[]>([]);
  const [availableTags, setAvailableTags] = useState<string[]>([]);
  const [tagPickerOpen, setTagPickerOpen] = useState(false);
  const readerTagBtnRef = useRef<HTMLButtonElement>(null);
  const [reextracting, setReextracting] = useState(false);
  const lastSyncedProgressRef = useRef<number>(-1);

  // Discover preview state
  const [previewData, setPreviewData] = useState<WebExtractResponse | null>(null);
  const [savingPreviewToQueue, setSavingPreviewToQueue] = useState(false);
  const [heroImageIdx, setHeroImageIdx] = useState(0);

  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [scrollProgress, setScrollProgress] = useState(0);
  const [desktopSidebarOpen, setDesktopSidebarOpen] = useState(false);
  const [mobileSidebarOpen, setMobileSidebarOpen] = useState(false);
  const [saveModalOpen, setSaveModalOpen] = useState(false);
  const [notebookOpen, setNotebookOpen] = useState(
    () => !isDiscoverPreview && searchParams.get('notebook') === '1',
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
    const reqSeq = ++loadSeqRef.current;
    setLoading(true);
    setError(null);
    setHeroImageIdx(0);

    if (isDiscoverPreview) {
      setItem(null);
      setContent(null);
      setAnnotations([]);
      if (!previewTargetUrl) {
        setPreviewData(null);
        setError(
          rawPreviewTargetUrl
            ? 'Unsupported article link. Only http:// and https:// URLs can be previewed.'
            : 'Missing article link to preview.',
        );
        setLoading(false);
        return;
      }
      try {
        const extracted = await api.extractArticlePreview(previewTargetUrl);
        if (loadSeqRef.current !== reqSeq) return;
        setPreviewData(extracted);
      } catch (err) {
        if (loadSeqRef.current !== reqSeq) return;
        setPreviewData(null);
        if (!discoverCard) {
          setError(err instanceof Error ? err.message : 'Unable to load article preview.');
        }
      } finally {
        if (loadSeqRef.current === reqSeq) {
          setLoading(false);
        }
      }
      return;
    }

    setPreviewData(null);
    if (!itemId) {
      setError('Article not found.');
      setLoading(false);
      return;
    }
    try {
      const [itemRes, contentRes, annRes, tagsRes] = await Promise.all([
        api.getLibraryItem(itemId),
        api.getArticleContent(itemId),
        api.listItemAnnotations(itemId).catch(() => ({ items: [] })),
        api.listTags().catch(() => ({ tags: [] })),
      ]);
      if (loadSeqRef.current !== reqSeq) return;
      setItem(itemRes);
      setContent(contentRes);
      setAnnotations(annRes.items || []);
      lastSyncedProgressRef.current = itemRes.progress_ratio ?? 0;
      const merged = new Set<string>(itemRes.tags || []);
      for (const t of tagsRes.tags || []) merged.add(t.name);
      setAvailableTags(Array.from(merged));
    } catch (err) {
      if (loadSeqRef.current !== reqSeq) return;
      setError(err instanceof Error ? err.message : 'Unable to load article.');
    } finally {
      if (loadSeqRef.current === reqSeq) {
        setLoading(false);
      }
    }
  }, [api, isDiscoverPreview, itemId, previewTargetUrl, rawPreviewTargetUrl, discoverCard]);

  useEffect(() => {
    void loadArticle();
    return () => {
      loadSeqRef.current += 1;
    };
  }, [loadArticle]);

  // Reading progress indicator along top bar bottom edge + debounced backend progress sync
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
  }, [content, previewData]);

  useEffect(() => {
    if (isDiscoverPreview || !item || !content || content.blocks.length === 0) return;
    if (scrollProgress <= 0.02) return;
    const prevRatio = lastSyncedProgressRef.current;
    const reachedEnd = scrollProgress >= 0.96 && prevRatio < 0.96;
    if (!reachedEnd && Math.abs(scrollProgress - prevRatio) < 0.08) return;

    const timer = window.setTimeout(() => {
      const locatorEls = articleRef.current?.querySelectorAll<HTMLElement>('[data-locator-id]');
      let visibleLocator = content.blocks[0]?.locator_id || '';
      if (locatorEls) {
        for (const el of locatorEls) {
          const rect = el.getBoundingClientRect();
          if (rect.bottom > 64) {
            visibleLocator = el.dataset.locatorId || visibleLocator;
            break;
          }
        }
      }
      if (!visibleLocator) return;
      const ratio = Number(Math.max(0, Math.min(1, scrollProgress)).toFixed(3));
      lastSyncedProgressRef.current = ratio;
      void api
        .updateReadingProgress(item.id, {
          progress_locator_id: visibleLocator,
          progress_ratio: ratio,
          read_revision: item.read_revision,
        })
        .then((res) => {
          setItem((cur) =>
            cur && cur.id === item.id
              ? {
                  ...cur,
                  progress_locator_id: res.progress_locator_id,
                  progress_ratio: res.progress_ratio,
                  is_completed: res.is_completed,
                  read_revision: res.read_revision,
                }
              : cur,
          );
        })
        .catch(() => {
          // Non-blocking background sync
        });
    }, 1500);

    return () => window.clearTimeout(timer);
  }, [api, isDiscoverPreview, item, content, scrollProgress]);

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
    if (isDiscoverPreview) return;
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
  }, [isDiscoverPreview, searchParams, loading, content, annotations, triggerHighlightFlash]);

  const syncSelectionToolbar = useCallback(() => {
    if (isDiscoverPreview || !articleRef.current || !content) return;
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
  }, [isDiscoverPreview, content]);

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

  const handleSaveDiscoverPreviewToQueue = useCallback(async () => {
    const targetUrl = sanitizeHttpUrl(previewData?.canonical_url) || previewTargetUrl;
    if (!targetUrl || savingPreviewToQueue) return;
    setSavingPreviewToQueue(true);
    try {
      const res = await api.importUrl({
        url: targetUrl,
        saved_via: 'manual',
        tags: discoverCard?.topics?.slice(0, 3) || [],
      });
      if (!res.deduplicated && typeof queueUnreadCount === 'number') {
        setQueueUnreadCount(queueUnreadCount + 1);
      }
      showToast(res.deduplicated ? 'Opened saved article' : 'Saved to Queue');
      navigate(`/item/${res.library_item.id}`, { replace: true });
    } catch (err) {
      showToast(err instanceof Error ? err.message : 'Unable to save article');
    } finally {
      setSavingPreviewToQueue(false);
    }
  }, [
    api,
    discoverCard,
    navigate,
    previewData,
    previewTargetUrl,
    queueUnreadCount,
    savingPreviewToQueue,
    setQueueUnreadCount,
    showToast,
  ]);

  const handleShareLink = useCallback(
    async (shareUrl: string) => {
      const safe = sanitizeHttpUrl(shareUrl);
      if (!safe) return;
      const ok = await copyTextToClipboard(safe);
      showToast(ok ? 'Link copied' : 'Could not copy link');
    },
    [showToast],
  );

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

      if (isDiscoverPreview) return;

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
    isDiscoverPreview,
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

  async function handleToggleReadStatus() {
    if (!item) return;
    const currentlyRead = item.is_completed || item.progress_ratio >= 0.95;
    const previous = item;
    setItem({
      ...item,
      is_completed: !currentlyRead,
      progress_ratio: currentlyRead ? 0 : 1,
    });
    try {
      const updated = await api.updateLibraryItem(item.id, {
        read_action: currentlyRead ? 'mark_unread' : 'mark_read',
        read_revision: item.read_revision,
      });
      setItem(updated);
      lastSyncedProgressRef.current = updated.progress_ratio;
      showToast(currentlyRead ? 'Marked as unread' : 'Marked as read');
    } catch {
      setItem(previous);
      showToast('Could not update reading status');
    }
  }

  async function handleUpdateTags(nextTags: string[]) {
    if (!item) return;
    const previous = item;
    setItem({ ...item, tags: nextTags });
    setAvailableTags((prev) => Array.from(new Set([...prev, ...nextTags])));
    try {
      const updated = await api.updateLibraryItem(item.id, { tags: nextTags });
      setItem(updated);
    } catch {
      setItem(previous);
      showToast('Could not update tags');
    }
  }

  async function handleReextractArticle() {
    if (!item || reextracting) return;
    setReextracting(true);
    try {
      await api.reextractLibraryItem(item.id);
      await loadArticle();
      showToast('Article refreshed');
    } catch (err) {
      showToast(err instanceof Error ? err.message : 'Unable to refresh article right now');
    } finally {
      setReextracting(false);
    }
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
        : readerSettings.surface === 'dark'
          ? 'reader-surface-dark'
          : '';

  const previewBlocks = useMemo(
    () => normalizePreviewBlocks(previewData?.blocks),
    [previewData?.blocks],
  );

  const isPendingLibraryLoad =
    !isDiscoverPreview && !error && Boolean(itemId) && (!item || item.id !== itemId || !content);

  if (loading || isPendingLibraryLoad) {
    return (
      <div className="min-h-screen bg-[var(--reader-canvas)] px-6 py-14">
        <div className="mx-auto max-w-[680px] space-y-5">
          <div className="h-3 w-28 animate-pulse rounded bg-[var(--bg-subtle)]" />
          <div className="h-10 w-4/5 animate-pulse rounded bg-[var(--bg-subtle)]" />
          <div className="h-4 w-1/2 animate-pulse rounded bg-[var(--bg-subtle)]" />
          <div className="mt-10 space-y-3">
            {[0, 1, 2, 3, 4].map((n) => (
              <div key={n} className="h-4 w-full animate-pulse rounded bg-[var(--bg-subtle)]" />
            ))}
          </div>
        </div>
      </div>
    );
  }

  if (isDiscoverPreview) {
    if (error || (!discoverCard && !previewData)) {
      return (
        <div className="flex min-h-screen items-center justify-center bg-[var(--reader-canvas)] p-6">
          <div className="max-w-md text-center">
            <p className="text-sm font-semibold text-[var(--text-primary)]">
              {error || 'Unable to load article preview.'}
            </p>
            <button
              type="button"
              onClick={() => navigate('/discover')}
              className="mt-4 rounded-full bg-[var(--accent-brand)] px-4 py-2 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)]"
            >
              Back to Discover
            </button>
          </div>
        </div>
      );
    }

    const previewTitle = previewData?.title || discoverCard?.title || 'Article Preview';
    const previewCanonicalUrl =
      sanitizeHttpUrl(previewData?.canonical_url) ||
      sanitizeHttpUrl(discoverCard?.canonical_url) ||
      previewTargetUrl;
    const previewPublisher =
      previewData?.site_name ||
      discoverCard?.publisher_site_name ||
      discoverCard?.source_name ||
      extractDomain(previewCanonicalUrl);
    const previewDomain =
      discoverCard?.source_domain?.replace(/^www\./, '') || extractDomain(previewCanonicalUrl);
    const previewAuthors =
      previewData?.authors && previewData.authors.length > 0
        ? previewData.authors
        : (discoverCard?.authors?.map((a) => a.name).filter(Boolean) ?? []);
    const previewMinutes =
      previewData?.estimated_reading_minutes || discoverCard?.reading_time_minutes || 4;
    const previewPublishDate = formatPublishDate(
      previewData?.published_at || discoverCard?.published_at,
    );
    const firstBlock = previewBlocks[0];
    const firstBlockIsImage =
      firstBlock?.block_type === 'image' || firstBlock?.block_type === 'cover';
    const firstBlockMedia = firstBlockIsImage ? sanitizeHttpUrl(firstBlock.media_ref) : null;
    const heroCandidates = Array.from(
      new Set(
        [
          sanitizeHttpUrl(previewData?.hero_image_url),
          sanitizeHttpUrl(discoverCard?.cover_image_url),
        ].filter((u): u is string => Boolean(u) && u !== firstBlockMedia),
      ),
    );
    const previewHeroUrl = heroCandidates[heroImageIdx] ?? null;
    const safeCanonicalHref = sanitizeHttpUrl(previewCanonicalUrl);
    const previewSummary = previewData?.summary || discoverCard?.summary || '';

    return (
      <div
        className={[
          'flex min-h-screen bg-[var(--reader-canvas)] text-[var(--reader-ink)] transition-colors',
          surfaceClass,
        ].join(' ')}
      >
        <AppSidebar
          desktopOpen={desktopSidebarOpen}
          mobileOpen={mobileSidebarOpen}
          queueUnreadCount={queueUnreadCount}
          notebookEntryCount={notebookEntryCount}
          onCollapseDesktop={() => setDesktopSidebarOpen(false)}
          onCloseMobile={() => setMobileSidebarOpen(false)}
          onSaveUrl={() => setSaveModalOpen(true)}
        />

        <div className="flex min-w-0 flex-1 flex-col">
          {/* Clean Horizontal Top Reader Utility Bar (Discover Preview) */}
          <header className="sticky top-0 z-30 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] backdrop-blur-md">
            <div className="flex h-14 items-center justify-between gap-3 px-4 sm:px-6">
              {/* Left: Sidebar Toggle + Back to Discover */}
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
                    desktopSidebarOpen ? 'lg:hidden' : '',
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

                <span
                  aria-hidden="true"
                  className={[
                    'h-4 w-px bg-[var(--border-hairline)]',
                    desktopSidebarOpen ? 'lg:hidden' : '',
                  ].join(' ')}
                />

                <button
                  type="button"
                  onClick={() => navigate('/discover')}
                  aria-label="Back to Discover"
                  data-testid="reader-back"
                  className="inline-flex shrink-0 items-center gap-1 rounded-full px-2 py-1.5 text-xs font-semibold text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                >
                  <ChevronLeft className="h-4 w-4" />
                  <span>Discover</span>
                </button>
              </div>

              {/* Center: Compact Title + Domain */}
              <div className="hidden min-w-0 flex-1 text-center md:block">
                <div className="truncate text-xs font-semibold text-[var(--text-primary)]">
                  {previewTitle}
                </div>
                <div className="truncate text-[11px] text-[var(--text-muted)]">
                  {previewDomain}
                </div>
              </div>

              {/* Right: Save to Queue + Share + Open Original + Aa Typography */}
              <div className="flex shrink-0 items-center gap-1">
                <button
                  type="button"
                  onClick={() => void handleSaveDiscoverPreviewToQueue()}
                  disabled={savingPreviewToQueue}
                  data-testid="reader-save-to-queue"
                  className="mr-1 inline-flex h-8 items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-3.5 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50 active:scale-[0.98]"
                >
                  {savingPreviewToQueue ? (
                    <Loader2 className="h-3.5 w-3.5 animate-spin" />
                  ) : (
                    <Bookmark className="h-3.5 w-3.5" />
                  )}
                  <span>Save to Queue</span>
                </button>

                {safeCanonicalHref && (
                  <button
                    type="button"
                    onClick={() => void handleShareLink(previewCanonicalUrl)}
                    aria-label="Share article link"
                    title="Copy link"
                    data-testid="reader-share"
                    className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                  >
                    <Share2 className="h-4 w-4" />
                  </button>
                )}

                {safeCanonicalHref && (
                  <a
                    href={safeCanonicalHref}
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
                  <TypographyPopover open={typographyOpen} placement="bottom-right" />
                </div>
              </div>
            </div>

            <div className="h-[2px] w-full bg-transparent">
              <div
                className="h-full bg-[var(--accent-brand)] transition-[width] duration-150"
                style={{ width: `${Math.round(scrollProgress * 100)}%` }}
              />
            </div>
          </header>

          {/* Pure Un-Boxed Full-Height Reading Canvas */}
          <main className="flex-1">
            <article
              ref={articleRef}
              data-testid="editorial-article"
              className="mx-auto w-full max-w-[680px] px-6 pb-24 pt-10 sm:px-8 sm:pt-12"
            >
              <header className="mb-8 border-b border-[var(--border-hairline)] pb-6">
                <div className="text-[13.5px] font-medium text-[var(--accent-link)]">
                  {previewPublisher}
                </div>

                <h1 className="mt-2.5 font-editorial text-[32px] font-bold leading-[1.15] tracking-[-0.025em] text-[var(--reader-ink)] sm:text-[40px]">
                  {previewTitle}
                </h1>

                <div className="mt-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-[13.5px] text-[var(--reader-muted)]">
                  {previewAuthors.length > 0 && (
                    <>
                      <span className="font-medium text-[var(--text-secondary)]">
                        {previewAuthors.join(', ')}
                      </span>
                      <span aria-hidden="true">·</span>
                    </>
                  )}
                  <span>{previewMinutes} min read</span>
                  {previewPublishDate && (
                    <>
                      <span aria-hidden="true">·</span>
                      <span>{previewPublishDate}</span>
                    </>
                  )}
                </div>
              </header>

              {previewHeroUrl && (
                <figure className="mb-8 overflow-hidden rounded-xl bg-[var(--bg-subtle)] ring-1 ring-inset ring-black/6 dark:ring-white/10">
                  <img
                    src={previewHeroUrl}
                    alt=""
                    referrerPolicy="no-referrer"
                    onError={() => setHeroImageIdx((idx) => idx + 1)}
                    className="mx-auto block max-h-[420px] w-full object-cover"
                  />
                </figure>
              )}

              {previewBlocks.length > 0 ? (
                <div
                  className={fontClass}
                  style={{
                    fontSize: `${readerSettings.fontSize}px`,
                    lineHeight: readerSettings.lineHeight,
                  }}
                >
                  <BlockRenderer
                    blocks={previewBlocks}
                    annotations={[]}
                    locatorAliases={previewData?.sidecar?.locator_aliases}
                    onHighlightClick={() => {}}
                  />
                </div>
              ) : (
                <div className="space-y-5">
                  {previewSummary && (
                    <p
                      className={`${fontClass} text-[var(--reader-ink)]`}
                      style={{
                        fontSize: `${readerSettings.fontSize}px`,
                        lineHeight: readerSettings.lineHeight,
                      }}
                    >
                      {previewSummary}
                    </p>
                  )}
                  <div className="rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 px-5 py-4 text-sm text-[var(--text-secondary)]">
                    <p>Full text preview is not available directly for this publisher.</p>
                    {safeCanonicalHref && (
                      <a
                        href={safeCanonicalHref}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="mt-3 inline-flex items-center gap-1.5 font-semibold text-[var(--accent-link)] hover:underline"
                      >
                        Read on {previewPublisher}
                        <ExternalLink className="h-3.5 w-3.5" />
                      </a>
                    )}
                  </div>
                </div>
              )}

              {/* Subtle Footer Prompt: Save to unlock Highlights & Notebook */}
              <footer className="mt-14 flex flex-wrap items-center justify-between gap-4 border-t border-[var(--border-hairline)] pt-6">
                <p className="text-xs text-[var(--text-muted)]">
                  Save to your Queue to highlight passages and capture notes in Notebook.
                </p>
                <button
                  type="button"
                  onClick={() => void handleSaveDiscoverPreviewToQueue()}
                  disabled={savingPreviewToQueue}
                  className="inline-flex h-8 items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-3.5 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50"
                >
                  <Bookmark className="h-3.5 w-3.5" />
                  <span>Save to Queue</span>
                </button>
              </footer>
            </article>
          </main>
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

  if (error || !item || !content) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[var(--reader-canvas)] p-6">
        <div className="max-w-md text-center">
          <p className="text-sm font-semibold text-[var(--text-primary)]">
            {error || 'Article not found.'}
          </p>
          <button
            type="button"
            onClick={() => navigate('/queue')}
            className="mt-4 rounded-full bg-[var(--accent-brand)] px-4 py-2 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)]"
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
  const safeArticleHref = sanitizeHttpUrl(item.article.canonical_url);
  const isItemRead = item.is_completed || item.progress_ratio >= 0.95;
  const needsReextract =
    item.article.access_state === 'fetch_failed' ||
    item.article.access_state === 'partial_extraction' ||
    content.blocks.length === 0;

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
        notebookEntryCount={notebookEntryCount}
        onCollapseDesktop={() => setDesktopSidebarOpen(false)}
        onCloseMobile={() => setMobileSidebarOpen(false)}
        onSaveUrl={() => setSaveModalOpen(true)}
      />

      <div className="relative flex min-w-0 flex-1 flex-col">
        {/* Whisper-Thin Reading Progress Hairline along top viewport edge */}
        <div className="pointer-events-none fixed left-0 right-0 top-0 z-40 h-[2px] bg-transparent">
          <div
            className="h-full bg-[var(--accent-brand)] transition-[width] duration-150"
            style={{ width: `${Math.round(scrollProgress * 100)}%` }}
          />
        </div>

        {/* Matter-Style Distraction-Free Floating Controls (Zero Full-Width Header Bar on Desktop) */}
        <header className="sticky top-0 z-30 flex items-center justify-between gap-3 bg-[var(--bg-topbar)] px-4 py-3 backdrop-blur-md lg:pointer-events-none lg:fixed lg:inset-x-0 lg:top-0 lg:bg-transparent lg:px-5 lg:py-4 lg:backdrop-blur-none">
          {/* Top-Left: Quiet Floating Sidebar Toggle + Back to Queue */}
          <div
            className={[
              'pointer-events-auto flex shrink-0 items-center gap-1 transition-all',
              desktopSidebarOpen ? 'lg:ml-[212px]' : '',
            ].join(' ')}
          >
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
                'flex h-8 w-8 items-center justify-center rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)]/90 text-[var(--text-muted)] backdrop-blur-xs transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
                desktopSidebarOpen ? 'lg:hidden' : '',
              ].join(' ')}
            >
              {desktopSidebarOpen || mobileSidebarOpen ? (
                <PanelLeftClose className="h-3.5 w-3.5" />
              ) : (
                <PanelLeft className="h-3.5 w-3.5" />
              )}
            </button>

            <button
              type="button"
              onClick={() => navigate('/queue')}
              aria-label="Back to Queue"
              data-testid="reader-back"
              className="inline-flex h-8 shrink-0 items-center gap-0.5 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-card)]/90 pl-2 pr-3 text-[12px] font-medium text-[var(--text-secondary)] backdrop-blur-xs transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <ChevronLeft className="h-3.5 w-3.5" />
              <span>Queue</span>
            </button>
          </div>

          {/* Top-Right: Quiet Floating Notebook Toggle (shifts cleanly left of docked Notebook on xl) */}
          <div
            className={[
              'pointer-events-auto flex shrink-0 items-center gap-1 transition-all',
              notebookOpen ? 'xl:mr-[356px]' : '',
            ].join(' ')}
          >
            <button
              type="button"
              onClick={toggleNotebook}
              aria-label="Toggle Notebook"
              aria-pressed={notebookOpen}
              data-testid="reader-top-notebook-toggle"
              className={[
                'inline-flex h-8 items-center gap-1.5 rounded-full border px-3 text-[12px] font-medium backdrop-blur-xs transition-colors',
                notebookOpen
                  ? 'border-[var(--border-strong)] bg-[var(--bg-subtle)] text-[var(--text-primary)]'
                  : 'border-[var(--border-hairline)] bg-[var(--bg-card)]/90 text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <NotebookPen className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">Notebook</span>
              {annotations.length > 0 && (
                <span className="tabular-nums text-[11px] text-[var(--text-muted)]">
                  {annotations.length}
                </span>
              )}
            </button>
          </div>
        </header>

        {/* Matter-Style Quiet Floating Left-Margin Tool Rail (Desktop) / Sticky Action Strip (Mobile) */}
        <aside
          aria-label="Reader actions"
          className={[
            'sticky top-[56px] z-20 flex items-center justify-center gap-1 border-b border-[var(--border-hairline)] bg-[var(--bg-topbar)] px-4 py-1.5 backdrop-blur-md lg:fixed lg:top-1/2 lg:-translate-y-1/2 lg:flex-col lg:border-b-0 lg:bg-transparent lg:px-0 lg:py-0 lg:backdrop-blur-none',
            desktopSidebarOpen ? 'lg:left-[232px]' : 'lg:left-5',
          ].join(' ')}
        >
          <button
            type="button"
            onClick={() => void handleToggleReadStatus()}
            aria-label={isItemRead ? 'Mark as unread' : 'Mark as read'}
            title={isItemRead ? 'Mark as unread' : 'Mark as read'}
            data-testid="reader-toggle-read"
            className={[
              'flex h-8 w-8 items-center justify-center rounded-full transition-colors',
              isItemRead
                ? 'text-[var(--text-primary)] hover:bg-[var(--bg-hover)]'
                : 'text-[var(--text-faint)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
            ].join(' ')}
          >
            {isItemRead ? <CheckCircle2 className="h-4 w-4" /> : <Circle className="h-4 w-4" />}
          </button>

          <button
            type="button"
            onClick={() => void handleToggleArchive()}
            aria-label={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
            title={item.state === 'archive' ? 'Move to Queue (E)' : 'Archive (E)'}
            data-testid="reader-archive"
            className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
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
            className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <Star
              className={[
                'h-4 w-4',
                item.is_favorite ? 'fill-[var(--text-primary)] text-[var(--text-primary)]' : '',
              ].join(' ')}
            />
          </button>

          {safeArticleHref && (
            <button
              type="button"
              onClick={() => void handleShareLink(item.article.canonical_url)}
              aria-label="Share article link"
              title="Copy link"
              data-testid="reader-share"
              className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              <Share2 className="h-4 w-4" />
            </button>
          )}

          {safeArticleHref && (
            <a
              href={safeArticleHref}
              target="_blank"
              rel="noopener noreferrer"
              aria-label="Open original article"
              title="Open original"
              className="flex h-8 w-8 items-center justify-center rounded-full text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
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
                  ? 'bg-[var(--bg-subtle)] text-[var(--text-primary)]'
                  : 'text-[var(--text-faint)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
              ].join(' ')}
            >
              <Type className="h-4 w-4" />
            </button>
            <TypographyPopover open={typographyOpen} placement="margin-left" />
          </div>
        </aside>

        {/* Main Workspace: Pure Infinite Reading Canvas + Seamless Docked Notebook Column */}
        <div className="flex flex-1 items-start">
          <div className="min-w-0 flex-1">
            <article
              ref={articleRef}
              data-testid="editorial-article"
              className="mx-auto w-full max-w-[660px] px-6 pb-28 pt-8 sm:px-8 lg:pt-16"
            >
              {/* Matter Editorial Masthead */}
              <header className="mb-8 border-b border-[var(--border-hairline)] pb-6">
                <div className="text-[11px] font-semibold uppercase tracking-[0.08em] text-[var(--text-faint)]">
                  {publisher}
                </div>

                <h1 className="mt-2 font-editorial text-[30px] font-bold leading-[1.16] tracking-[-0.025em] text-[var(--reader-ink)] sm:text-[36px]">
                  {item.article.title}
                </h1>

                <div className="mt-3.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-[13px] text-[var(--reader-muted)]">
                  {item.article.authors.length > 0 && (
                    <>
                      <span>{item.article.authors.join(', ')}</span>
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

                {/* Quiet Inline Matter Tags Strip + Subtle Tag Trigger */}
                <div className="mt-3.5 flex flex-wrap items-center gap-1.5">
                  {item.tags.map((tag) => (
                    <TagPill
                      key={tag}
                      tag={tag}
                      size="sm"
                      onClick={(clean) => navigate(`/tag/${encodeURIComponent(clean)}`)}
                      onRemove={(clean) =>
                        void handleUpdateTags(
                          item.tags.filter((t) => t.toLowerCase() !== clean.toLowerCase()),
                        )
                      }
                    />
                  ))}
                  <div className="relative">
                    <button
                      ref={readerTagBtnRef}
                      type="button"
                      onClick={() => setTagPickerOpen((v) => !v)}
                      data-testid="reader-add-tag-btn"
                      aria-expanded={tagPickerOpen}
                      className="inline-flex h-[22px] items-center gap-1 rounded-[5px] px-1.5 text-[11.5px] font-medium text-[var(--text-faint)] transition-colors hover:bg-[var(--bg-subtle)] hover:text-[var(--text-primary)]"
                    >
                      <Plus className="h-3 w-3" />
                      <span>Add tag</span>
                    </button>
                    <TagPickerPopover
                      open={tagPickerOpen}
                      anchorRef={readerTagBtnRef}
                      align="left"
                      selectedTags={item.tags}
                      availableTags={availableTags}
                      onClose={() => setTagPickerOpen(false)}
                      onChangeTags={(next) => void handleUpdateTags(next)}
                    />
                  </div>
                </div>
              </header>

              {needsReextract && (
                <div
                  data-testid="reader-reextract-banner"
                  className="mb-8 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-[var(--status-warning-border)] bg-[var(--status-warning-bg)] px-4 py-3 text-xs text-[var(--status-warning-fg)]"
                >
                  <span>
                    {content.blocks.length === 0
                      ? 'This article didn’t finish loading.'
                      : 'Some parts of this article may be incomplete.'}
                  </span>
                  <button
                    type="button"
                    disabled={reextracting}
                    onClick={() => void handleReextractArticle()}
                    className="inline-flex items-center gap-1.5 rounded-full bg-[var(--bg-card)] px-3 py-1 font-semibold text-[var(--text-primary)] shadow-xs ring-1 ring-[var(--border-hairline)] transition-colors hover:bg-[var(--bg-hover)] disabled:opacity-50"
                  >
                    {reextracting ? (
                      <Loader2 className="h-3 w-3 animate-spin" />
                    ) : (
                      <RefreshCw className="h-3 w-3" />
                    )}
                    <span>Reload article</span>
                  </button>
                </div>
              )}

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
          </div>

          {/* Seamless Full-Height Docked Notebook Column (wide desktop) / Slide-Over Drawer (narrow) */}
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
