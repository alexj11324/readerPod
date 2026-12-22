import { useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowUp,
  Copy,
  Download,
  Globe,
  Highlighter,
  MoreHorizontal,
  X,
} from 'lucide-react';
import type { Annotation, ContentBlock, HighlightColor, LibraryItem } from '../types/api';
import { computeAnnotationProgressPercent } from '../lib/utf16';

const ACCENT_BAR_BY_COLOR: Record<HighlightColor, string> = {
  yellow: 'border-l-[var(--hl-yellow-dot)]',
  blue: 'border-l-[var(--hl-blue-dot)]',
  green: 'border-l-[var(--hl-green-dot)]',
  pink: 'border-l-[var(--hl-pink-dot)]',
  purple: 'border-l-[var(--hl-purple-dot)]',
};

interface NotebookDrawerProps {
  open: boolean;
  item: LibraryItem;
  blocks: ContentBlock[];
  annotations: Annotation[];
  focusedAnnotationId?: string | null;
  onClose: () => void;
  onExportMarkdown: () => void;
  onSaveArticleNote: (note: string) => Promise<void>;
  onSaveAnnotationNote: (annotationId: string, noteBody: string) => Promise<void>;
  onDeleteAnnotation: (annotationId: string) => Promise<void>;
  onCopyText?: (text: string, label: string) => void;
  onJumpToAnnotation: (annotation: Annotation) => void;
}

interface HighlightNoteCardProps {
  annotation: Annotation;
  progressPercent: number | null;
  isFocused: boolean;
  onSaveNote: (annotationId: string, noteBody: string) => Promise<void>;
  onDelete: (annotationId: string) => Promise<void>;
  onCopyText?: (text: string, label: string) => void;
  onJump: (annotation: Annotation) => void;
}

function HighlightNoteCard({
  annotation,
  progressPercent,
  isFocused,
  onSaveNote,
  onDelete,
  onCopyText,
  onJump,
}: HighlightNoteCardProps) {
  const [draft, setDraft] = useState(annotation.note_body || '');
  const [saving, setSaving] = useState(false);
  const [menuOpen, setMenuOpen] = useState(false);
  const textareaRef = useRef<HTMLTextAreaElement>(null);

  useEffect(() => {
    setDraft(annotation.note_body || '');
  }, [annotation.note_body]);

  useEffect(() => {
    if (isFocused) {
      const timer = window.setTimeout(() => {
        textareaRef.current?.focus();
        textareaRef.current?.scrollIntoView?.({ behavior: 'smooth', block: 'nearest' });
      }, 60);
      return () => window.clearTimeout(timer);
    }
  }, [isFocused]);

  const dirty = draft.trim() !== (annotation.note_body || '').trim();
  const hasNote = (annotation.note_body || '').trim().length > 0;
  const isUnresolvedOpenWeb = !annotation.start_locator_id;
  const isFromOpenWeb = annotation.source_context === 'web' || isUnresolvedOpenWeb;

  async function submitNote(nextText?: string) {
    if (saving) return;
    setSaving(true);
    try {
      const val = (nextText ?? draft).trim();
      await onSaveNote(annotation.id, val);
    } finally {
      setSaving(false);
    }
  }

  const estimatedVisualWidth = Array.from(draft).reduce(
    (acc, ch) => acc + (ch.charCodeAt(0) > 0x2e80 ? 2 : 1),
    0,
  );
  const noteRows =
    estimatedVisualWidth > 72 || draft.split('\n').length >= 3
      ? 3
      : estimatedVisualWidth > 26 || draft.includes('\n')
        ? 2
        : 1;

  return (
    <div
      data-testid={`notebook-card-${annotation.id}`}
      className={[
        'rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/55 p-3.5 transition-colors',
        isFocused ? 'ring-2 ring-[var(--accent-link)]/50' : '',
      ].join(' ')}
    >
      {/* Top Meta Row: Progress % + Open Web pill + 6-item overflow menu (NotebookView.swift) */}
      <div className="mb-2 flex items-center justify-between gap-2">
        <div className="flex items-center gap-1.5">
          {progressPercent !== null && (
            <span className="text-[11px] font-semibold tabular-nums text-[var(--text-faint)]">
              {progressPercent}%
            </span>
          )}
          {annotation.presentation_style === 'underline' && (
            <span className="rounded-full bg-[var(--bg-card)] px-2 py-0.5 text-[10px] font-medium text-[var(--text-muted)] ring-1 ring-[var(--border-hairline)]">
              Underline
            </span>
          )}
          {isFromOpenWeb && (
            <span
              data-testid={`open-web-pill-${annotation.id}`}
              className="inline-flex items-center gap-1 rounded-full bg-[var(--bg-card)] px-2 py-0.5 text-[10.5px] font-medium text-[var(--text-secondary)] ring-1 ring-[var(--border-hairline)]"
            >
              <Globe className="h-2.5 w-2.5" />
              Open Web
            </span>
          )}
        </div>

        <div className="relative">
          <button
            type="button"
            onClick={() => setMenuOpen((v) => !v)}
            aria-label="Highlight options"
            aria-expanded={menuOpen}
            data-testid={`notebook-card-menu-${annotation.id}`}
            className="rounded-lg p-1 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <MoreHorizontal className="h-4 w-4" />
          </button>

          {menuOpen && (
            <div
              role="menu"
              onMouseLeave={() => setMenuOpen(false)}
              className="rp-card absolute right-0 top-full z-30 mt-1 w-44 p-1 text-xs shadow-xl"
            >
              {!isUnresolvedOpenWeb && (
                <button
                  type="button"
                  role="menuitem"
                  onClick={() => {
                    setMenuOpen(false);
                    onJump(annotation);
                  }}
                  className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
                >
                  Go to highlight
                </button>
              )}
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  setMenuOpen(false);
                  onCopyText?.(annotation.quoted_text, 'Highlight copied');
                }}
                className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
              >
                Copy highlight
              </button>
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  setMenuOpen(false);
                  textareaRef.current?.focus();
                }}
                className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
              >
                Edit note
              </button>
              {hasNote && (
                <>
                  <button
                    type="button"
                    role="menuitem"
                    onClick={() => {
                      setMenuOpen(false);
                      onCopyText?.(annotation.note_body, 'Note copied');
                    }}
                    className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--text-primary)] hover:bg-[var(--bg-hover)]"
                  >
                    Copy note
                  </button>
                  <button
                    type="button"
                    role="menuitem"
                    onClick={() => {
                      setMenuOpen(false);
                      setDraft('');
                      void submitNote('');
                    }}
                    className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-red-600 hover:bg-[var(--bg-hover)] dark:text-red-400"
                  >
                    Delete note
                  </button>
                </>
              )}
              <div className="my-1 h-px bg-[var(--border-hairline)]" />
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  setMenuOpen(false);
                  void onDelete(annotation.id);
                }}
                className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-red-600 hover:bg-[var(--bg-hover)] dark:text-red-400"
              >
                Delete highlight
              </button>
            </div>
          )}
        </div>
      </div>

      {/* Vertical Color Bar Quote (NotebookView.swift) */}
      <button
        type="button"
        onClick={() => onJump(annotation)}
        disabled={isUnresolvedOpenWeb}
        title={isUnresolvedOpenWeb ? 'Saved from open web' : 'Go to highlight'}
        className={[
          'block w-full border-l-[3px] pl-3 text-left font-editorial text-[14px] leading-[1.55] text-[var(--text-primary)]',
          ACCENT_BAR_BY_COLOR[annotation.color] || ACCENT_BAR_BY_COLOR.yellow,
          isUnresolvedOpenWeb ? 'cursor-default' : 'cursor-pointer hover:opacity-80',
        ].join(' ')}
      >
        “{annotation.quoted_text}”
      </button>

      {/* Inline Note Editor directly below */}
      <div className="mt-2.5 flex items-end gap-1.5 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-card)] px-2.5 py-1.5 focus-within:border-[var(--accent-link)]">
        <textarea
          ref={textareaRef}
          rows={noteRows}
          value={draft}
          onChange={(e) => setDraft(e.target.value)}
          onKeyDown={(e) => {
            if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
              e.preventDefault();
              void submitNote();
            }
          }}
          placeholder="Add a note…"
          aria-label="Highlight note"
          data-testid={`notebook-note-input-${annotation.id}`}
          className="w-full resize-none bg-transparent text-[12.5px] leading-relaxed text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
        />
        <button
          type="button"
          onClick={() => void submitNote()}
          disabled={saving || (!dirty && !draft.trim())}
          aria-label="Save note"
          title="Save note (Cmd+Enter)"
          data-testid={`notebook-note-submit-${annotation.id}`}
          className={[
            'flex h-6 w-6 shrink-0 items-center justify-center rounded-full transition-all',
            dirty
              ? 'bg-[var(--accent-link)] text-white hover:opacity-90 active:scale-95'
              : 'bg-[var(--bg-control)] text-[var(--text-faint)]',
          ].join(' ')}
        >
          <ArrowUp className="h-3.5 w-3.5" />
        </button>
      </div>
    </div>
  );
}

/**
 * ReaderPod Notebook Panel (aligned with `NotebookView.swift`):
 * - Docked rounded `.rp-card` on `#F3F3F5`/`#0B0B0D` canvas on desktop (`>= 1280px`)
 * - Responsive slide-over sheet on narrow viewports
 * - Article Note FIRST at the very top (always visible even when 0 highlights exist)
 * - Highlights in document order + 6-item overflow menu + purposeful empty state
 */
export function NotebookDrawer({
  open,
  item,
  blocks,
  annotations,
  focusedAnnotationId,
  onClose,
  onExportMarkdown,
  onSaveArticleNote,
  onSaveAnnotationNote,
  onDeleteAnnotation,
  onCopyText,
  onJumpToAnnotation,
}: NotebookDrawerProps) {
  const [articleNote, setArticleNote] = useState(item.note || '');
  const [savingArticleNote, setSavingArticleNote] = useState(false);

  useEffect(() => {
    setArticleNote(item.note || '');
  }, [item.id, item.note]);

  const orderedEntries = useMemo(() => {
    const blockOrder = new Map<string, number>();
    blocks.forEach((b, idx) => blockOrder.set(b.locator_id, idx));

    return annotations
      .map((ann) => {
        const blockIdx = ann.start_locator_id
          ? (blockOrder.get(ann.start_locator_id) ?? Number.MAX_SAFE_INTEGER)
          : Number.MAX_SAFE_INTEGER;
        const progressPercent = computeAnnotationProgressPercent(ann, blocks);
        return { annotation: ann, blockIdx, progressPercent };
      })
      .sort((a, b) => {
        if (a.blockIdx !== b.blockIdx) return a.blockIdx - b.blockIdx;
        if (a.annotation.start_offset !== b.annotation.start_offset) {
          return a.annotation.start_offset - b.annotation.start_offset;
        }
        return a.annotation.created_at.localeCompare(b.annotation.created_at);
      });
  }, [annotations, blocks]);

  if (!open) return null;

  const articleNoteDirty = articleNote.trim() !== (item.note || '').trim();

  async function submitArticleNote() {
    if (savingArticleNote) return;
    setSavingArticleNote(true);
    try {
      await onSaveArticleNote(articleNote.trim());
    } finally {
      setSavingArticleNote(false);
    }
  }

  const panelBody = (
    <div className="flex h-full flex-col">
      {/* Header */}
      <div className="flex items-center justify-between border-b border-[var(--border-hairline)] px-4 py-3.5">
        <div className="min-w-0">
          <div className="flex items-center gap-2">
            <h2 className="text-[14.5px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
              Notebook
            </h2>
            {annotations.length > 0 && (
              <span className="rounded-full bg-[var(--badge-hl-bg)] px-2 py-0.5 text-[11px] font-semibold tabular-nums text-[var(--badge-hl-fg)]">
                {annotations.length}
              </span>
            )}
          </div>
          <p className="truncate text-[11.5px] text-[var(--text-muted)]">
            {item.article.title}
          </p>
        </div>

        <div className="flex shrink-0 items-center gap-1">
          <button
            type="button"
            onClick={onExportMarkdown}
            aria-label="Export Markdown"
            title="Copy Markdown"
            data-testid="notebook-export-md"
            className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <Download className="h-4 w-4" />
          </button>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close Notebook"
            title="Close Notebook (Esc)"
            data-testid="notebook-collapse"
            className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <X className="h-4 w-4" />
          </button>
        </div>
      </div>

      {/* Scrollable Body */}
      <div className="flex-1 overflow-y-auto px-4 py-4 space-y-4">
        {/* Article Note FIRST (always visible even with 0 highlights) */}
        <section aria-label="Article note">
          <div className="rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/55 p-3 focus-within:border-[var(--accent-link)]">
            <div className="flex items-start gap-2.5">
              <div
                aria-hidden="true"
                className="mt-1 h-8 w-[3px] shrink-0 rounded-full bg-[var(--accent-link)]"
              />
              <textarea
                rows={3}
                value={articleNote}
                onChange={(e) => setArticleNote(e.target.value)}
                onKeyDown={(e) => {
                  if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
                    e.preventDefault();
                    void submitArticleNote();
                  }
                }}
                placeholder="Add a note about this article…"
                aria-label="Article note"
                data-testid="notebook-article-note"
                className="w-full resize-none bg-transparent text-[13px] leading-relaxed text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
              />
            </div>
            <div className="mt-2 flex items-center justify-between pl-3">
              <span className="text-[11px] font-medium text-[var(--text-faint)]">
                Article Note
              </span>
              <div className="flex items-center gap-1.5">
                {articleNote.trim() && onCopyText && (
                  <button
                    type="button"
                    onClick={() => onCopyText(articleNote.trim(), 'Article note copied')}
                    aria-label="Copy article note"
                    className="rounded-md p-1 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                  >
                    <Copy className="h-3.5 w-3.5" />
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => void submitArticleNote()}
                  disabled={savingArticleNote || !articleNoteDirty}
                  aria-label="Save article note"
                  className={[
                    'rounded-full px-2.5 py-1 text-[11px] font-semibold transition-all',
                    articleNoteDirty
                      ? 'bg-[var(--accent-link)] text-white hover:opacity-90 active:scale-95'
                      : 'bg-[var(--bg-control)] text-[var(--text-faint)]',
                  ].join(' ')}
                >
                  Save
                </button>
              </div>
            </div>
          </div>
        </section>

        {/* Highlights in Document Order */}
        {orderedEntries.length === 0 ? (
          <div className="rounded-xl border border-dashed border-[var(--border-hairline)] px-4 py-8 text-center">
            <Highlighter className="mx-auto h-5 w-5 text-[var(--text-faint)]" />
            <p className="mt-2.5 text-[13.5px] font-semibold text-[var(--text-primary)]">
              No Highlights Yet
            </p>
            <p className="mt-1 text-xs leading-relaxed text-[var(--text-muted)]">
              Highlight any passage in the article to capture quotes and margin notes here.
            </p>
          </div>
        ) : (
          <div className="space-y-3">
            {orderedEntries.map(({ annotation, progressPercent }) => (
              <HighlightNoteCard
                key={annotation.id}
                annotation={annotation}
                progressPercent={progressPercent}
                isFocused={focusedAnnotationId === annotation.id}
                onSaveNote={onSaveAnnotationNote}
                onDelete={onDeleteAnnotation}
                onCopyText={onCopyText}
                onJump={onJumpToAnnotation}
              />
            ))}
          </div>
        )}
      </div>
    </div>
  );

  return (
    <>
      {/* Narrow viewport dimmed backdrop only */}
      <div
        aria-hidden="true"
        onClick={onClose}
        className="fixed inset-0 z-30 bg-black/30 backdrop-blur-[1px] xl:hidden"
      />

      {/* Single mounted Notebook panel: slide-over on narrow viewports, docked .rp-card on wide desktop */}
      <aside
        aria-label="Notebook panel"
        data-testid="notebook-drawer"
        className="fixed inset-y-0 right-0 z-40 w-full max-w-[360px] shrink-0 overflow-hidden border-l border-[var(--border-hairline)] bg-[var(--bg-card)] shadow-2xl xl:sticky xl:top-[76px] xl:z-10 xl:h-[calc(100vh-96px)] xl:w-[348px] xl:max-w-none xl:rounded-2xl xl:border xl:shadow-xs"
      >
        {panelBody}
      </aside>
    </>
  );
}
