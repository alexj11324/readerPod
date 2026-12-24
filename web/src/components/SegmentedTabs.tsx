import React from 'react';

export interface SegmentedTabItem<T extends string> {
  id: T;
  label: string;
  count?: number;
  icon?: React.ComponentType<{ className?: string; 'aria-hidden'?: boolean }>;
  testId?: string;
}

interface SegmentedTabsProps<T extends string> {
  items: ReadonlyArray<SegmentedTabItem<T>>;
  value: T;
  onChange: (next: T) => void;
  ariaLabel: string;
  mode?: 'tablist' | 'group';
  size?: 'sm' | 'md';
  hideCountsOnMobile?: boolean;
  className?: string;
  'data-testid'?: string;
}

/**
 * Canonical shadcn/ui segmented TabsList primitive shared across ReaderPod Web.
 * Provides an unmistakable recessed track + elevated active trigger so clickable
 * view switches are visually distinct from static page headings and metadata.
 */
export function SegmentedTabs<T extends string>({
  items,
  value,
  onChange,
  ariaLabel,
  mode = 'tablist',
  size = 'md',
  hideCountsOnMobile = false,
  className = '',
  'data-testid': testId,
}: SegmentedTabsProps<T>) {
  const isTablist = mode === 'tablist';
  const trackHeight = size === 'sm' ? 'h-[30px]' : 'h-[32px]';
  const triggerSizing =
    size === 'sm'
      ? 'h-[24px] px-2 text-[12px] gap-1'
      : 'h-[26px] px-2.5 text-[12.5px] gap-1.5';

  return (
    <div
      role={isTablist ? 'tablist' : 'group'}
      aria-label={ariaLabel}
      data-testid={testId}
      className={[
        'inline-flex shrink-0 items-center rounded-lg bg-[var(--bg-subtle)] p-[3px] ring-1 ring-inset ring-[var(--border-hairline)]',
        trackHeight,
        className,
      ]
        .filter(Boolean)
        .join(' ')}
    >
      {items.map((item) => {
        const active = item.id === value;
        const Icon = item.icon;
        return (
          <button
            key={item.id}
            type="button"
            role={isTablist ? 'tab' : undefined}
            aria-selected={isTablist ? active : undefined}
            aria-pressed={!isTablist ? active : undefined}
            data-testid={item.testId}
            onClick={() => onChange(item.id)}
            className={[
              'inline-flex shrink-0 cursor-pointer items-center justify-center whitespace-nowrap rounded-[6px] font-medium leading-[1.35] transition-all focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent-link)]',
              triggerSizing,
              active
                ? 'bg-[var(--bg-card)] text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.08)] ring-1 ring-black/[0.06] dark:bg-[var(--bg-active)] dark:ring-white/[0.10]'
                : 'text-[var(--text-muted)] hover:text-[var(--text-primary)]',
            ].join(' ')}
          >
            {Icon && (
              <Icon
                aria-hidden={true}
                className={[
                  'h-3.5 w-3.5 shrink-0',
                  active ? 'text-[var(--text-primary)]' : 'text-[var(--text-muted)]',
                ].join(' ')}
              />
            )}
            <span>{item.label}</span>
            {typeof item.count === 'number' && (
              <span
                className={[
                  'text-[11px] font-medium tabular-nums',
                  hideCountsOnMobile ? 'hidden sm:inline' : '',
                  active ? 'text-[var(--text-secondary)]' : 'text-[var(--text-faint)]',
                ]
                  .filter(Boolean)
                  .join(' ')}
              >
                {item.count}
              </span>
            )}
          </button>
        );
      })}
    </div>
  );
}
