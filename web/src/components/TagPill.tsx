import React from 'react';
import { X } from 'lucide-react';
import { getTagTone, normalizeTagName } from '../lib/tagColors';

export interface TagPillProps {
  tag: string;
  size?: 'xs' | 'sm' | 'md';
  variant?: 'default' | 'tinted';
  count?: number;
  onClick?: (tag: string, event: React.MouseEvent<HTMLButtonElement>) => void;
  onRemove?: (tag: string, event: React.MouseEvent<HTMLButtonElement>) => void;
  className?: string;
  'data-testid'?: string;
}

/**
 * Refined pastel-tinted semantic tag chip with crisp color dot — zero `#` prefix,
 * bringing calm scannable color to ReaderPod's pure white & black chrome.
 */
export function TagPill({
  tag,
  size = 'sm',
  variant = 'default',
  count,
  onClick,
  onRemove,
  className = '',
  'data-testid': testId,
}: TagPillProps) {
  const cleanTag = normalizeTagName(tag) || tag.trim();
  const tone = getTagTone(cleanTag);

  const sizeClasses =
    size === 'xs'
      ? 'h-[22px] gap-1.5 px-2 text-[11px] leading-[1.45]'
      : size === 'md'
        ? 'h-[28px] gap-1.5 px-2.5 text-[12px] leading-[1.45]'
        : 'h-[24px] gap-1.5 px-2 text-[11.5px] leading-[1.45]';

  const dotSizeClass = size === 'xs' ? 'h-1.5 w-1.5' : 'h-[7px] w-[7px]';

  const variantClasses =
    variant === 'tinted'
      ? 'bg-[var(--accent-brand)] text-[var(--accent-brand-fg)]'
      : tone.tintedClass;

  const baseClasses = [
    'inline-flex max-w-full items-center rounded-[5px] font-medium tracking-[-0.005em] transition-colors',
    sizeClasses,
    variantClasses,
    className,
  ].join(' ');

  const dotEl = (
    <span
      aria-hidden="true"
      className={[
        'shrink-0 rounded-full',
        dotSizeClass,
        variant === 'tinted' ? 'bg-current opacity-75' : tone.dotClass,
      ].join(' ')}
    />
  );

  if (onClick && !onRemove) {
    return (
      <button
        type="button"
        data-testid={testId}
        onClick={(e) => onClick(cleanTag, e)}
        className={`${baseClasses} cursor-pointer ring-1 ring-inset ring-current/15 hover:ring-current/30 focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent-link)]`}
      >
        {dotEl}
        <span className="truncate">{cleanTag}</span>
        {typeof count === 'number' && (
          <span className="ml-0.5 tabular-nums opacity-65">{count}</span>
        )}
      </button>
    );
  }

  return (
    <span data-testid={testId} className={baseClasses}>
      {onClick ? (
        <button
          type="button"
          onClick={(e) => onClick(cleanTag, e)}
          className="inline-flex min-w-0 items-center gap-1.5 cursor-pointer focus:outline-none"
        >
          {dotEl}
          <span className="truncate">{cleanTag}</span>
        </button>
      ) : (
        <>
          {dotEl}
          <span className="truncate">{cleanTag}</span>
        </>
      )}
      {typeof count === 'number' && (
        <span className="ml-0.5 tabular-nums opacity-65">{count}</span>
      )}
      {onRemove && (
        <button
          type="button"
          onClick={(e) => {
            e.stopPropagation();
            onRemove(cleanTag, e);
          }}
          aria-label={`Remove tag ${cleanTag}`}
          className="-mr-0.5 inline-flex h-4 w-4 shrink-0 items-center justify-center rounded opacity-60 transition-colors hover:bg-black/8 hover:opacity-100 dark:hover:bg-white/12 cursor-pointer"
        >
          <X className="h-2.5 w-2.5" />
        </button>
      )}
    </span>
  );
}
