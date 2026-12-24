import { Copy, Highlighter, MessageSquareText, Trash2, Underline } from 'lucide-react';
import type { Annotation, HighlightColor, PresentationStyle } from '../types/api';

const COLOR_SWATCHES: Array<{ color: HighlightColor; label: string; dotVar: string }> = [
  { color: 'yellow', label: 'Yellow', dotVar: 'var(--hl-yellow-dot)' },
  { color: 'blue', label: 'Blue', dotVar: 'var(--hl-blue-dot)' },
  { color: 'green', label: 'Green', dotVar: 'var(--hl-green-dot)' },
  { color: 'pink', label: 'Pink', dotVar: 'var(--hl-pink-dot)' },
];

interface HighlightEditPopoverProps {
  annotation: Annotation;
  rect: { top: number; left: number; width: number; bottom: number };
  onEditNote: (annotation: Annotation) => void;
  onChangeColor: (annotation: Annotation, color: HighlightColor) => void;
  onToggleStyle: (annotation: Annotation, style: PresentationStyle) => void;
  onCopy: (annotation: Annotation) => void;
  onDelete: (annotation: Annotation) => void;
}

export function HighlightEditPopover({
  annotation,
  rect,
  onEditNote,
  onChangeColor,
  onToggleStyle,
  onCopy,
  onDelete,
}: HighlightEditPopoverProps) {
  const centerX = rect.left + rect.width / 2;
  const viewportWidth = typeof window !== 'undefined' ? window.innerWidth : 1280;
  const clampedX = Math.max(175, Math.min(viewportWidth - 175, centerX));
  const showBelow = rect.top < 110;
  const topY = showBelow ? rect.bottom + 12 : rect.top - 12;

  const currentStyle: PresentationStyle =
    annotation.presentation_style === 'underline' ? 'underline' : 'highlight';
  const nextStyle: PresentationStyle = currentStyle === 'highlight' ? 'underline' : 'highlight';

  return (
    <div
      role="dialog"
      aria-label="Edit highlight"
      data-testid="highlight-edit-popover"
      style={{
        position: 'fixed',
        left: `${clampedX}px`,
        top: `${topY}px`,
        transform: showBelow ? 'translate(-50%, 0)' : 'translate(-50%, -100%)',
      }}
      className="z-40 select-none"
      onMouseDown={(e) => e.stopPropagation()}
    >
      <div className="flex items-center gap-1 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-popover)] px-2.5 py-1.5 text-[var(--text-primary)] shadow-[var(--shadow-popover)]">
        <div className="flex items-center gap-1.5 px-1" role="group" aria-label="Highlight color">
          {COLOR_SWATCHES.map(({ color, label, dotVar }) => {
            const active = annotation.color === color;
            return (
              <button
                key={color}
                type="button"
                aria-label={`Set highlight color ${label}`}
                aria-pressed={active}
                title={label}
                data-testid={`edit-popover-color-${color}`}
                onClick={() => onChangeColor(annotation, color)}
                style={{ backgroundColor: dotVar }}
                className={[
                  'h-4 w-4 rounded-full transition-transform hover:scale-110 active:scale-95',
                  active
                    ? 'ring-2 ring-[var(--text-primary)] ring-offset-2 ring-offset-[var(--bg-popover)]'
                    : 'ring-1 ring-inset ring-black/15 dark:ring-white/25',
                ].join(' ')}
              />
            );
          })}
        </div>

        <div className="mx-1 h-4 w-px bg-[var(--border-hairline)]" aria-hidden="true" />

        <button
          type="button"
          onClick={() => onToggleStyle(annotation, nextStyle)}
          aria-label={nextStyle === 'underline' ? 'Switch to Underline' : 'Switch to Highlight'}
          title={nextStyle === 'underline' ? 'Switch to Underline' : 'Switch to Highlight'}
          data-testid="edit-popover-toggle-style"
          className="inline-flex h-7 items-center gap-1 rounded-full px-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          {nextStyle === 'underline' ? (
            <Underline className="h-3.5 w-3.5" />
          ) : (
            <Highlighter className="h-3.5 w-3.5" />
          )}
          <span>{nextStyle === 'underline' ? 'Underline' : 'Highlight'}</span>
        </button>

        <button
          type="button"
          onClick={() => onEditNote(annotation)}
          aria-label={annotation.note_body.trim() ? 'Edit note' : 'Add note'}
          title={annotation.note_body.trim() ? 'Edit note' : 'Add note'}
          data-testid="edit-popover-note"
          className="inline-flex h-7 items-center gap-1 rounded-full px-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          <MessageSquareText className="h-3.5 w-3.5" />
          <span>{annotation.note_body.trim() ? 'Edit Note' : 'Note'}</span>
        </button>

        <button
          type="button"
          onClick={() => onCopy(annotation)}
          aria-label="Copy highlight"
          title="Copy"
          data-testid="edit-popover-copy"
          className="flex h-7 w-7 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          <Copy className="h-3.5 w-3.5" />
        </button>

        <button
          type="button"
          onClick={() => onDelete(annotation)}
          aria-label="Remove highlight"
          title="Remove"
          data-testid="edit-popover-delete"
          className="flex h-7 w-7 items-center justify-center rounded-full text-[var(--text-secondary)] transition-colors hover:bg-[var(--status-danger-bg)] hover:text-[var(--status-danger-fg)] active:scale-95"
        >
          <Trash2 className="h-3.5 w-3.5" />
        </button>
      </div>
    </div>
  );
}
