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

const SWATCH_BY_COLOR: Record<HighlightColor, string> = {
  yellow: 'bg-[var(--hl-yellow-dot)]',
  blue: 'bg-[var(--hl-blue-dot)]',
  green: 'bg-[var(--hl-green-dot)]',
  pink: 'bg-[var(--hl-pink-dot)]',
  purple: 'bg-[var(--hl-purple-dot)]',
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

interface HighlightNoteEntryProps {
  annotation: Annotation;
  progressPercent: number | null;
  isFocused: boolean;
  onSaveNote: (annotationId: string, noteBody: string) => Promise<void>;
  onDelete: (annotationId: string) => Promise<void>;
  onCopyText?: (text: string, label: string) => void;
  onJump: (annotation: Annotation) => void;
}

function HighlightNoteEntry({
  annotation,
  progressPercent,
  isFocused,
  onSaveNote,
  onDelete,
  onCopyText,
  onJump,
}: HighlightNoteEntryProps) {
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
        'px-5 py-4 transition-colors',
        isFocused ? 'bg-[var(--bg-hover)]' : '',
      ].join(' ')}
    >
      {/* Top Meta Row: Color Swatch + Progress % + Open Web pill + Overflow Menu */}
      <div className="mb-2 flex items-center justify-between gap-2">
        <div className="flex items-center gap-2">
          <span
            aria-hidden="true"
            className={[
              'h-2 w-2 shrink-0 rounded-full',
              SWATCH_BY_COLOR[annotation.color] || SWATCH_BY_COLOR.yellow,
            ].join(' ')}
          />
          {progressPercent !== null && (
            <span className="text-[11px] font-medium tabular-nums text-[var(--text-faint)]">
              {progressPercent}%
            </span>
          )}
          {annotation.presentation_style === 'underline' && (
            <span className="text-[10.5px] font-medium text-[var(--text-muted)]">
              Underline
            </span>
          )}
          {isFromOpenWeb && (
            <span
              data-testid={`open-web-pill-${annotation.id}`}
              className="inline-flex items-center gap-1 rounded-full bg-[var(--bg-control)]/70 px-2 py-0.5 text-[10.5px] font-medium text-[var(--text-secondary)]"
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
              className="rp-card absolute right-0 top-full z-30 mt-1 w-44 p-1 text-xs shadow-[var(--shadow-popover)]"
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
                    className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--status-danger-fg)] hover:bg-[var(--status-danger-bg)]"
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
                className="flex w-full items-center rounded-lg px-2.5 py-1.5 text-left text-[var(--status-danger-fg)] hover:bg-[var(--status-danger-bg)]"
              >
                Delete highlight
              </button>
            </div>
          )}
        </div>
      </div>

      {/* Flat Editorial Quote directly on sidebar surface */}
      <button
        type="button"
        onClick={() => onJump(annotation)}
        disabled={isUnresolvedOpenWeb}
        title={isUnresolvedOpenWeb ? 'Saved from open web' : 'Go to highlight'}
        className={[
          'block w-full text-left font-editorial text-[14.5px] leading-[1.6] text-[var(--text-primary)]',
          isUnresolvedOpenWeb ? 'cursor-default' : 'cursor-pointer hover:opacity-75',
        ].join(' ')}
      >
        “{annotation.quoted_text}”
      </button>

      {/* Flat Inline Note Input (zero nested card-inside-card borders) */}
      <div className="mt-2.5 flex items-end gap-2 rounded-lg bg-black/[0.035] px-2.5 py-2 transition-colors focus-within:bg-[var(--bg-card)] focus-within:ring-1 focus-within:ring-[var(--border-strong)] dark:bg-white/[0.045]">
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
          className="w-full resize-none bg-transparent text-[12.5px] leading-[1.55] text-[var(--text-secondary)] placeholder:text-[var(--text-faint)] focus:text-[var(--text-primary)] focus:outline-none"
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
              ? 'bg-[var(--accent-brand)] text-[var(--accent-brand-fg)] hover:bg-[var(--accent-brand-hover)] active:scale-95'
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
 * - Flat, hairline-separated editorial margin column directly on the docked sidebar surface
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
      {/* Calm Minimal Header (zero duplicate truncated article title) */}
      <div className="flex items-center justify-between border-b border-[var(--border-hairline)] px-5 py-3.5">
        <div className="flex min-w-0 items-center gap-2">
          <h2 className="text-[14px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
            Notebook
          </h2>
          {annotations.length > 0 && (
            <span className="rounded-full bg-[var(--bg-control)] px-2 py-0.5 text-[11px] font-semibold tabular-nums text-[var(--text-secondary)]">
              {annotations.length}
            </span>
          )}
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

      {/* Flat Hairline-Separated Scrollable Body */}
      <div className="flex-1 divide-y divide-[var(--border-hairline)] overflow-y-auto">
        {/* Article Note FIRST (flat editorial section, zero outer card box) */}
        <section aria-label="Article note" className="px-5 py-4">
          <div className="flex items-center justify-between gap-2">
            <span className="text-[11px] font-semibold uppercase tracking-[0.06em] text-[var(--text-faint)]">
              Article Note
            </span>
            <div className="flex items-center gap-1.5">
              {articleNote.trim() && onCopyText && (
                <button
                  type="button"
                  onClick={() => onCopyText(articleNote.trim(), 'Article note copied')}
                  aria-label="Copy article note"
                  className="rounded-md p-1 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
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
                  'rounded-full px-2.5 py-0.5 text-[11px] font-semibold transition-all',
                  articleNoteDirty
                    ? 'bg-[var(--accent-brand)] text-[var(--accent-brand-fg)] hover:bg-[var(--accent-brand-hover)] active:scale-95'
                    : 'bg-[var(--bg-control)] text-[var(--text-faint)]',
                ].join(' ')}
              >
                Save
              </button>
            </div>
          </div>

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
            className="mt-2.5 w-full resize-none rounded-lg bg-transparent py-0.5 text-[13px] leading-[1.6] text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
          />
        </section>

        {/* Highlights in Document Order */}
        {orderedEntries.length === 0 ? (
          <div className="px-5 py-10 text-center">
            <Highlighter className="mx-auto h-5 w-5 text-[var(--text-faint)]" />
            <p className="mt-2.5 text-[13.5px] font-semibold text-[var(--text-primary)]">
              No Highlights Yet
            </p>
            <p className="mt-1 text-xs leading-relaxed text-[var(--text-muted)]">
              Highlight any passage in the article to capture quotes and margin notes here.
            </p>
          </div>
        ) : (
          <div className="divide-y divide-[var(--border-hairline)]">
            {orderedEntries.map(({ annotation, progressPercent }) => (
              <HighlightNoteEntry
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
        className="fixed inset-0 z-30 bg-black/35 backdrop-blur-[2px] xl:hidden"
      />

      {/* Single mounted Notebook panel: slide-over on narrow viewports, seamless full-height docked column on desktop */}
      <aside
        aria-label="Notebook panel"
        data-testid="notebook-drawer"
        className="fixed inset-y-0 right-0 z-40 w-full max-w-[360px] shrink-0 overflow-hidden border-l border-[var(--border-hairline)] bg-[var(--bg-sidebar)] shadow-2xl xl:sticky xl:top-0 xl:z-10 xl:h-screen xl:w-[356px] xl:max-w-none xl:border-l xl:shadow-none"
      >
        {panelBody}
      </aside>
    </>
  );
}
