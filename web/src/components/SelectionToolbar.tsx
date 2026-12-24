import { Copy, MessageSquarePlus, Underline } from 'lucide-react';
import type { HighlightColor, PresentationStyle } from '../types/api';

const READERPOD_COLORS: Array<{ color: HighlightColor; label: string; dotVar: string }> = [
  { color: 'yellow', label: 'Highlight Yellow', dotVar: 'var(--hl-yellow-dot)' },
  { color: 'blue', label: 'Highlight Blue', dotVar: 'var(--hl-blue-dot)' },
  { color: 'green', label: 'Highlight Green', dotVar: 'var(--hl-green-dot)' },
  { color: 'pink', label: 'Highlight Pink', dotVar: 'var(--hl-pink-dot)' },
];

interface SelectionToolbarProps {
  rect: {
    top: number;
    left: number;
    right: number;
    bottom: number;
    width: number;
    height: number;
  };
  onHighlight: (color: HighlightColor, style: PresentationStyle) => void;
  onAddNote: () => void;
  onCopyQuote: () => void;
}

/**
 * Multi-color adaptive ReaderPod Selection Pill (Superhuman Docs + ADR-0047):
 * 4 native highlight color dots (Yellow, Blue, Green, Pink) + Underline style + Note + Copy.
 */
export function SelectionToolbar({
  rect,
  onHighlight,
  onAddNote,
  onCopyQuote,
}: SelectionToolbarProps) {
  const centerX = rect.left + rect.width / 2;
  const viewportWidth = typeof window !== 'undefined' ? window.innerWidth : 1280;
  const viewportHeight = typeof window !== 'undefined' ? window.innerHeight : 900;
  const clampedX = Math.max(170, Math.min(viewportWidth - 170, centerX));
  const showBelow = rect.top < 110;
  const rawTopY = showBelow ? rect.bottom + 12 : rect.top - 12;
  const topY = showBelow
    ? Math.max(64, Math.min(viewportHeight - 56, rawTopY))
    : Math.max(108, Math.min(viewportHeight - 16, rawTopY));

  return (
    <div
      role="toolbar"
      aria-label="Selection highlight actions"
      data-testid="selection-toolbar"
      style={{
        position: 'fixed',
        left: `${clampedX}px`,
        top: `${topY}px`,
        transform: showBelow ? 'translate(-50%, 0)' : 'translate(-50%, -100%)',
      }}
      className="z-40 select-none"
      onMouseDown={(e) => {
        // Keep browser DOM selection alive when clicking toolbar actions
        e.preventDefault();
      }}
    >
      <div className="relative flex items-center gap-1 rounded-full border border-[var(--border-hairline)] bg-[var(--bg-popover)] px-2.5 py-1.5 text-[var(--text-primary)] shadow-[var(--shadow-popover)]">
        {/* 4 one-click native highlight color dots */}
        <div className="flex items-center gap-1.5 px-1" role="group" aria-label="Highlight colors">
          {READERPOD_COLORS.map(({ color, label, dotVar }) => (
            <button
              key={color}
              type="button"
              onClick={() => onHighlight(color, 'highlight')}
              aria-label={label}
              title={label}
              data-testid={
                color === 'yellow'
                  ? 'selection-action-highlight'
                  : `selection-action-highlight-${color}`
              }
              style={{ backgroundColor: dotVar }}
              className="h-5 w-5 rounded-full ring-1 ring-inset ring-black/15 transition-transform hover:scale-110 active:scale-95 dark:ring-white/25"
            />
          ))}
        </div>

        <div className="mx-1 h-4 w-px bg-[var(--border-hairline)]" aria-hidden="true" />

        {/* Explicit Underline style (ADR-0047 solid colored underline, zero fill) */}
        <button
          type="button"
          onClick={() => onHighlight('blue', 'underline')}
          aria-label="Underline"
          title="Underline (U)"
          data-testid="selection-action-underline"
          className="inline-flex h-7 items-center gap-1 rounded-full px-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          <Underline className="h-3.5 w-3.5" />
          <span className="hidden sm:inline">Underline</span>
        </button>

        {/* Note */}
        <button
          type="button"
          onClick={onAddNote}
          aria-label="Add Note"
          title="Note (N)"
          data-testid="selection-action-note"
          className="inline-flex h-7 items-center gap-1 rounded-full px-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          <MessageSquarePlus className="h-3.5 w-3.5" />
          <span className="hidden sm:inline">Note</span>
        </button>

        {/* Copy */}
        <button
          type="button"
          onClick={onCopyQuote}
          aria-label="Copy Quote"
          title="Copy Quote"
          data-testid="selection-action-copy"
          className="inline-flex h-7 items-center gap-1 rounded-full px-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] active:scale-95"
        >
          <Copy className="h-3.5 w-3.5" />
          <span className="hidden sm:inline">Copy</span>
        </button>
      </div>
    </div>
  );
}
