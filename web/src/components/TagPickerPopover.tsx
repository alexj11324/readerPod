import React, { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { Check, Plus, Search } from 'lucide-react';
import { getTagTone, normalizeTagName } from '../lib/tagColors';

export interface TagPickerPopoverProps {
  open: boolean;
  selectedTags: string[];
  availableTags: string[];
  align?: 'left' | 'right';
  anchorRef?: React.RefObject<HTMLElement | null>;
  onClose: () => void;
  onChangeTags: (nextTags: string[]) => void | Promise<void>;
}

interface PortalCoords {
  top: number;
  left: number;
}

const POPOVER_WIDTH = 240;
const POPOVER_ESTIMATED_HEIGHT = 268;
const VIEWPORT_MARGIN = 8;

/**
 * Inline tag selector & creator popover.
 * Portals to `document.body` with fixed viewport coordinates when `anchorRef`
 * is provided so sibling rows, sticky bars, or scroll containers can never
 * clip or block clicks on tag options.
 */
export function TagPickerPopover({
  open,
  selectedTags,
  availableTags,
  align = 'right',
  anchorRef,
  onClose,
  onChangeTags,
}: TagPickerPopoverProps) {
  const containerRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState('');
  const [coords, setCoords] = useState<PortalCoords | null>(null);

  useLayoutEffect(() => {
    if (!open || !anchorRef?.current) {
      setCoords(null);
      return;
    }

    const updatePosition = () => {
      const anchor = anchorRef.current;
      if (!anchor) return;
      const rect = anchor.getBoundingClientRect();
      const vw = window.innerWidth;
      const vh = window.innerHeight;

      const rawLeft = align === 'right' ? rect.right - POPOVER_WIDTH : rect.left;
      const left = Math.max(
        VIEWPORT_MARGIN,
        Math.min(rawLeft, vw - POPOVER_WIDTH - VIEWPORT_MARGIN),
      );

      const spaceBelow = vh - rect.bottom;
      const popoverHeight = containerRef.current?.offsetHeight || POPOVER_ESTIMATED_HEIGHT;
      const openAbove = spaceBelow < popoverHeight + 12 && rect.top > popoverHeight + 12;
      const top = openAbove
        ? Math.max(VIEWPORT_MARGIN, rect.top - popoverHeight - 6)
        : Math.min(vh - popoverHeight - VIEWPORT_MARGIN, rect.bottom + 6);

      setCoords({ top, left });
    };

    updatePosition();
    window.addEventListener('resize', updatePosition);
    window.addEventListener('scroll', updatePosition, true);
    return () => {
      window.removeEventListener('resize', updatePosition);
      window.removeEventListener('scroll', updatePosition, true);
    };
  }, [open, align, anchorRef]);

  useEffect(() => {
    if (!open) {
      setQuery('');
      return;
    }
    const timer = window.setTimeout(() => inputRef.current?.focus(), 16);
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        onClose();
      }
    };
    const onPointerDown = (e: MouseEvent) => {
      const target = e.target as Node;
      if (containerRef.current?.contains(target)) return;
      if (anchorRef?.current?.contains(target)) return;
      onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    document.addEventListener('mousedown', onPointerDown);
    return () => {
      window.clearTimeout(timer);
      window.removeEventListener('keydown', onKeyDown);
      document.removeEventListener('mousedown', onPointerDown);
    };
  }, [open, onClose, anchorRef]);

  const normalizedSelected = useMemo(
    () => selectedTags.map(normalizeTagName).filter(Boolean),
    [selectedTags],
  );
  const selectedSet = useMemo(() => new Set(normalizedSelected), [normalizedSelected]);

  const mergedTags = useMemo(() => {
    const all = new Set<string>();
    for (const t of normalizedSelected) all.add(t);
    for (const t of availableTags) {
      const clean = normalizeTagName(t);
      if (clean) all.add(clean);
    }
    return Array.from(all).sort((a, b) => {
      const aSel = selectedSet.has(a) ? 0 : 1;
      const bSel = selectedSet.has(b) ? 0 : 1;
      if (aSel !== bSel) return aSel - bSel;
      return a.localeCompare(b);
    });
  }, [normalizedSelected, availableTags, selectedSet]);

  const normalizedQuery = normalizeTagName(query);

  const filteredTags = useMemo(() => {
    if (!normalizedQuery) return mergedTags;
    return mergedTags.filter((t) => t.includes(normalizedQuery));
  }, [mergedTags, normalizedQuery]);

  const canCreate = Boolean(normalizedQuery && !mergedTags.includes(normalizedQuery));

  if (!open) return null;

  function toggleTag(tag: string) {
    const clean = normalizeTagName(tag);
    if (!clean) return;
    const next = selectedSet.has(clean)
      ? normalizedSelected.filter((t) => t !== clean)
      : [...normalizedSelected, clean];
    void onChangeTags(next);
  }

  function handleCreate() {
    if (!normalizedQuery) return;
    if (!selectedSet.has(normalizedQuery)) {
      void onChangeTags([...normalizedSelected, normalizedQuery]);
    }
    setQuery('');
  }

  function handleKeyDown(e: React.KeyboardEvent<HTMLInputElement>) {
    if (e.key === 'Enter') {
      e.preventDefault();
      if (canCreate) {
        handleCreate();
      } else if (filteredTags.length > 0) {
        toggleTag(filteredTags[0]);
        setQuery('');
      }
    }
  }

  const usePortal = Boolean(anchorRef && typeof document !== 'undefined');

  const popoverNode = (
    <div
      ref={containerRef}
      role="dialog"
      aria-label="Edit tags"
      data-testid="tag-picker-popover"
      onClick={(e) => e.stopPropagation()}
      onMouseDown={(e) => e.stopPropagation()}
      style={
        usePortal && coords
          ? { position: 'fixed', top: `${coords.top}px`, left: `${coords.left}px`, width: `${POPOVER_WIDTH}px` }
          : undefined
      }
      className={[
        'overflow-hidden rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-popover)] shadow-[var(--shadow-popover)]',
        usePortal
          ? 'z-[120]'
          : `absolute top-full z-50 mt-1.5 w-60 ${align === 'right' ? 'right-0' : 'left-0'}`,
      ].join(' ')}
    >
      <div className="flex items-center gap-2 border-b border-[var(--border-hairline)] px-3 py-2">
        <Search className="h-3.5 w-3.5 shrink-0 text-[var(--text-faint)]" aria-hidden="true" />
        <input
          ref={inputRef}
          type="text"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          onKeyDown={handleKeyDown}
          placeholder="Find or create tag…"
          aria-label="Find or create tag"
          data-testid="tag-picker-input"
          className="w-full bg-transparent text-xs text-[var(--text-primary)] placeholder:text-[var(--text-faint)] focus:outline-none"
        />
      </div>

      <div className="max-h-64 overflow-y-auto p-1.5">
        {canCreate && (
          <button
            type="button"
            onClick={handleCreate}
            data-testid="tag-picker-create-btn"
            className="flex w-full items-center gap-2 rounded-xl px-2.5 py-2 text-left text-xs font-medium text-[var(--accent-link)] transition-colors hover:bg-[var(--accent-brand-soft)]"
          >
            <Plus className="h-3.5 w-3.5 shrink-0" />
            <span className="truncate">Create “{normalizedQuery}”</span>
          </button>
        )}

        {filteredTags.length === 0 && !canCreate ? (
          <p className="px-2.5 py-4 text-center text-xs text-[var(--text-muted)]">
            Type a tag name and press Enter.
          </p>
        ) : filteredTags.length > 0 ? (
          <div role="listbox" aria-label="Available tags">
            {filteredTags.map((tag) => {
              const active = selectedSet.has(tag);
              const tone = getTagTone(tag);
              return (
                <button
                  key={tag}
                  type="button"
                  role="option"
                  aria-selected={active}
                  data-testid={`tag-picker-option-${tag}`}
                  onClick={() => toggleTag(tag)}
                  className={[
                    'flex w-full items-center justify-between gap-2 rounded-lg px-2.5 py-1.5 text-left text-xs transition-colors',
                    active
                      ? 'bg-[var(--bg-subtle)] font-medium text-[var(--text-primary)]'
                      : 'text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]',
                  ].join(' ')}
                >
                  <span className="flex min-w-0 items-center gap-2">
                    <span
                      aria-hidden="true"
                      className={`h-2 w-2 shrink-0 rounded-full ${tone.dotClass}`}
                    />
                    <span className="truncate">{tag}</span>
                  </span>
                  {active && (
                    <Check className="h-3.5 w-3.5 shrink-0 text-[var(--text-primary)]" />
                  )}
                </button>
              );
            })}
          </div>
        ) : null}
      </div>
    </div>
  );

  if (usePortal) {
    return createPortal(popoverNode, document.body);
  }

  return popoverNode;
}
