import { Link } from 'react-router-dom';
import {
  Archive,
  ArchiveRestore,
  CheckCircle2,
  Circle,
  Highlighter,
  Star,
  Trash2,
} from 'lucide-react';
import type { LibraryItem } from '../types/api';
import {
  estimateReadingMinutes,
  getDomainMonogram,
  getDomainMonogramStyle,
} from '../lib/format';

export type RowDensity = 'compact' | 'summary';

interface ArticleRowProps {
  item: LibraryItem;
  highlightCount?: number;
  density?: RowDensity;
  onToggleRead?: (item: LibraryItem) => void;
  onToggleArchive: (item: LibraryItem) => void;
  onToggleFavorite: (item: LibraryItem) => void;
  onDelete: (item: LibraryItem) => void;
  onTagClick?: (tag: string) => void;
}

function ProgressGlyph({ ratio, completed }: { ratio: number; completed: boolean }) {
  if (completed || ratio >= 0.95) {
    return (
      <CheckCircle2
        className="h-3.5 w-3.5 shrink-0 text-emerald-600 dark:text-emerald-400"
        aria-label="Read"
      />
    );
  }
  const clamped = Math.max(0, Math.min(1, ratio));
  if (clamped <= 0.02) {
    return (
      <span
        aria-label="Unread"
        className="inline-block h-1.5 w-1.5 shrink-0 rounded-full bg-[var(--accent-link)]"
      />
    );
  }
  const radius = 5.5;
  const circumference = 2 * Math.PI * radius;
  const offset = circumference * (1 - clamped);
  return (
    <svg
      width="13"
      height="13"
      viewBox="0 0 14 14"
      className="shrink-0 -rotate-90"
      aria-label={`${Math.round(clamped * 100)}% read`}
    >
      <circle
        cx="7"
        cy="7"
        r={radius}
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        className="text-[var(--border-strong)]"
      />
      <circle
        cx="7"
        cy="7"
        r={radius}
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeDasharray={circumference}
        strokeDashoffset={offset}
        strokeLinecap="round"
        className="text-[var(--accent-link)]"
      />
    </svg>
  );
}

function normalizeIdentityToken(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9\u4e00-\u9fff]+/g, '');
}

function authorOverlapsDomain(author: string, domain: string): boolean {
  const normAuthor = normalizeIdentityToken(author);
  if (!normAuthor) return false;
  const cleanedDomain = domain.replace(/^www\./i, '');
  const domainStem = cleanedDomain.split('.')[0] || cleanedDomain;
  const normStem = normalizeIdentityToken(domainStem);
  if (!normStem) return false;
  if (normAuthor === normStem) return true;
  if (normAuthor.length >= 3 && normStem.length >= 3) {
    return normStem.includes(normAuthor) || normAuthor.includes(normStem);
  }
  return false;
}

/**
 * Un-boxed editorial article row rendered directly on `#FFFFFF` / `#0B0B0D` canvas
 * with crisp 18px publisher mark, decluttered metadata line, and quiet hover actions.
 */
export function ArticleRow({
  item,
  highlightCount = 0,
  density = 'compact',
  onToggleRead,
  onToggleArchive,
  onToggleFavorite,
  onDelete,
  onTagClick,
}: ArticleRowProps) {
  const { article } = item;
  const totalMinutes = estimateReadingMinutes(article);
  const isRead = item.is_completed || item.progress_ratio >= 0.95;
  const remainingMinutes = isRead
    ? 0
    : Math.max(1, Math.round(totalMinutes * (1 - Math.max(0, Math.min(0.95, item.progress_ratio)))));
  const effectiveHighlights = highlightCount || item.highlight_count || 0;
  const publisher = article.source_domain.replace(/^www\./, '').trim();
  const primaryAuthor = (article.authors[0] || '').trim();
  const overlapsDomain = Boolean(primaryAuthor && authorOverlapsDomain(primaryAuthor, publisher));
  const primaryLabel = overlapsDomain ? primaryAuthor : publisher || primaryAuthor;
  const secondaryAuthor = primaryAuthor && !overlapsDomain && publisher ? primaryAuthor : '';
  const monogram = getDomainMonogram(
    article.source_domain,
    overlapsDomain ? primaryAuthor : undefined,
  );
  const monogramStyle = getDomainMonogramStyle(article.source_domain);

  return (
    <div
      data-testid={`article-row-${item.id}`}
      className="group relative -mx-2.5 flex items-start justify-between gap-4 rounded-xl px-2.5 py-4 transition-colors hover:bg-[var(--bg-hover)]"
    >
      <div className="min-w-0 flex-1">
        {/* Crisp Decluttered Metadata Line: Publisher Monogram + Status + Source/Author + Reading Time */}
        <div className="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-[12px] text-[var(--text-muted)]">
          <span
            aria-hidden="true"
            className={[
              'inline-flex h-[18px] w-[18px] shrink-0 items-center justify-center rounded-[5px] text-[10px] font-semibold select-none ring-1 ring-inset ring-black/6 dark:ring-white/10',
              monogramStyle,
            ].join(' ')}
          >
            {monogram}
          </span>
          <ProgressGlyph ratio={item.progress_ratio} completed={item.is_completed} />
          <span className="truncate font-medium text-[var(--text-secondary)]">
            {primaryLabel}
          </span>
          {secondaryAuthor && (
            <>
              <span aria-hidden="true">·</span>
              <span className="truncate">{secondaryAuthor}</span>
            </>
          )}
          <span aria-hidden="true">·</span>
          <span className="tabular-nums">
            {isRead ? `${totalMinutes} min read` : `${remainingMinutes} min left`}
          </span>
        </div>

        {/* Headline */}
        <Link
          to={`/item/${item.id}`}
          className="mt-1.5 block text-[16.5px] font-semibold leading-[1.35] tracking-[-0.015em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)] focus:outline-none focus-visible:underline"
        >
          {article.title}
        </Link>

        {/* Optional Summary / Article Note */}
        {density === 'summary' && item.note.trim() && (
          <p className="mt-1.5 max-w-[68ch] line-clamp-2 text-[13.5px] leading-[1.55] text-[var(--text-secondary)]">
            {item.note.trim()}
          </p>
        )}

        {/* Quiet Tags Row */}
        {item.tags.length > 0 && (
          <div className="mt-2 flex flex-wrap items-center gap-1.5">
            {item.tags.slice(0, 4).map((tag) => (
              <button
                key={tag}
                type="button"
                onClick={(e) => {
                  e.stopPropagation();
                  onTagClick?.(tag);
                }}
                className="rounded-md bg-[var(--bg-subtle)] px-2 py-0.5 text-[11px] font-medium text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]"
              >
                #{tag}
              </button>
            ))}
          </div>
        )}
      </div>

      {/* Right Cluster: Quiet Favorite Indicator + Highlight Badge + Hover Actions */}
      <div className="flex shrink-0 items-center gap-1.5 pt-0.5">
        {item.is_favorite && (
          <Star
            className="h-3.5 w-3.5 shrink-0 fill-amber-400 text-amber-400 group-hover:hidden group-focus-within:hidden"
            aria-label="Favorite"
          />
        )}
        {effectiveHighlights > 0 && (
          <Link
            to={`/item/${item.id}?notebook=1`}
            title={`${effectiveHighlights} highlight${effectiveHighlights === 1 ? '' : 's'}`}
            data-testid={`highlight-badge-${item.id}`}
            className="inline-flex items-center gap-1 rounded-full bg-[var(--badge-hl-bg)] px-2 py-0.5 text-[11.5px] font-semibold tabular-nums text-[var(--badge-hl-fg)] transition-opacity hover:opacity-85"
          >
            <Highlighter className="h-3 w-3" />
            <span>{effectiveHighlights}</span>
          </Link>
        )}

        <div className="hidden items-center gap-0.5 group-hover:flex group-focus-within:flex">
          {onToggleRead && (
            <button
              type="button"
              onClick={() => onToggleRead(item)}
              aria-label={isRead ? 'Mark as unread' : 'Mark as read'}
              title={isRead ? 'Mark as unread' : 'Mark as read'}
              className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]"
            >
              {isRead ? (
                <Circle className="h-4 w-4" />
              ) : (
                <CheckCircle2 className="h-4 w-4" />
              )}
            </button>
          )}
          <button
            type="button"
            onClick={() => onToggleFavorite(item)}
            aria-label={item.is_favorite ? 'Remove from favorites' : 'Add to favorites'}
            title={item.is_favorite ? 'Unfavorite' : 'Favorite'}
            className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]"
          >
            <Star
              className={[
                'h-4 w-4',
                item.is_favorite ? 'fill-amber-400 text-amber-400' : '',
              ].join(' ')}
            />
          </button>
          <button
            type="button"
            onClick={() => onToggleArchive(item)}
            aria-label={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
            title={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
            className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]"
          >
            {item.state === 'archive' ? (
              <ArchiveRestore className="h-4 w-4" />
            ) : (
              <Archive className="h-4 w-4" />
            )}
          </button>
          <button
            type="button"
            onClick={() => onDelete(item)}
            aria-label="Delete item"
            title="Delete"
            className="rounded-lg p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-red-600 dark:hover:text-red-400"
          >
            <Trash2 className="h-4 w-4" />
          </button>
        </div>
      </div>
    </div>
  );
}
