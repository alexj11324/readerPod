import { useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  Archive,
  ArchiveRestore,
  BookmarkPlus,
  CheckCircle2,
  Circle,
  Highlighter,
  Star,
  StickyNote,
  Tag,
  Trash2,
} from 'lucide-react';
import type { LibraryItem } from '../types/api';
import {
  estimateReadingMinutes,
  getDomainMonogram,
  getDomainMonogramStyle,
} from '../lib/format';
import { TagPill } from './TagPill';
import { TagPickerPopover } from './TagPickerPopover';

export type RowDensity = 'compact' | 'summary';

interface ArticleRowProps {
  item: LibraryItem;
  highlightCount?: number;
  density?: RowDensity;
  inset?: boolean;
  availableTags?: string[];
  onSaveToQueue?: (item: LibraryItem) => void;
  onToggleRead?: (item: LibraryItem) => void;
  onToggleArchive: (item: LibraryItem) => void;
  onToggleFavorite: (item: LibraryItem) => void;
  onUpdateTags?: (item: LibraryItem, nextTags: string[]) => void | Promise<void>;
  onDelete: (item: LibraryItem) => void;
  onTagClick?: (tag: string) => void;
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
 * Matter-inspired ultra-clean 2-line editorial row directly on pure monochrome canvas:
 * - Left: 34px rounded publisher monogram
 * - Center: Strictly 2 lines (bold title + quiet author/domain/date); optional excerpt in summary mode
 * - Right: Quiet whisper-gray rectangular tag chips + subtle reading status (`5 min · Unread`),
 *   smoothly crossfading into zero-shift hover actions.
 */
export function ArticleRow({
  item,
  highlightCount = 0,
  density = 'compact',
  inset = false,
  availableTags = [],
  onSaveToQueue,
  onToggleRead,
  onToggleArchive,
  onToggleFavorite,
  onUpdateTags,
  onDelete,
  onTagClick,
}: ArticleRowProps) {
  const [tagPickerOpen, setTagPickerOpen] = useState(false);
  const tagBtnRef = useRef<HTMLButtonElement>(null);
  const { article } = item;
  const totalMinutes = estimateReadingMinutes(article);
  const isRead = item.is_completed || item.progress_ratio >= 0.95;
  const remainingMinutes = isRead
    ? totalMinutes
    : Math.max(1, Math.round(totalMinutes * (1 - Math.max(0, Math.min(0.95, item.progress_ratio)))));
  const effectiveHighlights = highlightCount || item.highlight_count || 0;
  const publisher = article.source_domain.replace(/^www\./, '').trim();
  const primaryAuthor = (article.authors[0] || '').trim();
  const overlapsDomain = Boolean(primaryAuthor && authorOverlapsDomain(primaryAuthor, publisher));
  const primaryLabel = overlapsDomain ? primaryAuthor : primaryAuthor || publisher;
  const secondaryDomain = primaryAuthor && !overlapsDomain && publisher ? publisher : '';
  const publishedYear = article.published_at ? new Date(article.published_at).getFullYear() : null;
  const monogram = getDomainMonogram(
    article.source_domain,
    overlapsDomain ? primaryAuthor : undefined,
  );
  const monogramStyle = getDomainMonogramStyle(article.source_domain);
  const hasExcerpt = density === 'summary' && Boolean(item.note.trim());

  return (
    <div
      data-testid={`article-row-${item.id}`}
      className={[
        'group relative flex justify-between gap-2.5 py-3.5 transition-colors hover:bg-[var(--bg-hover)] sm:gap-4',
        hasExcerpt ? 'items-start' : 'items-center',
        inset
          ? 'px-4 sm:px-5 first:rounded-t-xl last:rounded-b-xl'
          : '-mx-2.5 rounded-lg px-2.5',
      ].join(' ')}
    >
      <div className={['flex min-w-0 flex-1 gap-3.5', hasExcerpt ? 'items-start' : 'items-center'].join(' ')}>
        {/* Left: Crisp 34px publisher monogram */}
        <span
          aria-hidden="true"
          className={[
            'flex h-[34px] w-[34px] shrink-0 items-center justify-center rounded-lg text-[13px] font-semibold select-none',
            hasExcerpt ? 'mt-0.5' : '',
            monogramStyle,
          ].join(' ')}
        >
          {monogram}
        </span>

        {/* Center: Strictly 2 clean lines (Title + Author/Domain/Year) */}
        <div className="min-w-0 flex-1">
          <Link
            to={`/item/${item.id}`}
            className="block truncate text-[14.5px] font-semibold leading-[1.35] tracking-[-0.012em] text-[var(--text-primary)] focus:outline-none focus-visible:underline"
          >
            {article.title}
          </Link>

          <div className="mt-0.5 flex items-center gap-1.5 truncate text-[12.5px] text-[var(--text-muted)]">
            {primaryLabel && <span className="truncate">{primaryLabel}</span>}
            {secondaryDomain && (
              <>
                <span aria-hidden="true">·</span>
                <span className="truncate">{secondaryDomain}</span>
              </>
            )}
            {publishedYear && Number.isFinite(publishedYear) && (
              <>
                <span aria-hidden="true">·</span>
                <span className="shrink-0 tabular-nums">{publishedYear}</span>
              </>
            )}
          </div>

          {hasExcerpt && (
            <p className="mt-1.5 flex max-w-[68ch] items-start gap-1.5 text-[12.5px] leading-[1.5] text-[var(--text-secondary)]">
              <StickyNote
                aria-hidden="true"
                className="mt-0.5 h-3 w-3 shrink-0 text-[var(--text-faint)]"
              />
              <span className="line-clamp-2">{item.note.trim()}</span>
            </p>
          )}
        </div>
      </div>

      {/* Right Cluster: Always-visible clickable tags & highlights + non-overlapping hover action slot */}
      <div className="flex shrink-0 items-center gap-1.5 sm:gap-2">
        {item.is_favorite && (
          <Star
            className={[
              'h-3 w-3 shrink-0 fill-[var(--text-primary)] text-[var(--text-primary)] transition-opacity duration-150',
              tagPickerOpen
                ? 'opacity-0'
                : 'group-hover:opacity-0 group-focus-within:opacity-0',
            ].join(' ')}
            aria-label="Favorite"
          />
        )}

        {effectiveHighlights > 0 && (
          <Link
            to={`/item/${item.id}?notebook=1`}
            title={`${effectiveHighlights} highlight${effectiveHighlights === 1 ? '' : 's'}`}
            data-testid={`highlight-badge-${item.id}`}
            className="inline-flex h-[22px] items-center gap-1 rounded-[5px] border border-[var(--border-hairline)] bg-[var(--bg-card)] px-1.5 text-[11px] font-medium leading-[1.4] tabular-nums text-[var(--text-secondary)] shadow-[0_1px_1px_rgba(0,0,0,0.03)] transition-colors hover:border-[var(--border-strong)] hover:bg-[var(--bg-subtle)] hover:text-[var(--text-primary)]"
          >
            <Highlighter className="h-2.5 w-2.5" />
            <span>{effectiveHighlights}</span>
          </Link>
        )}

        {item.tags.length > 0 && (
          <div className="hidden items-center gap-1 sm:flex">
            {item.tags.slice(0, 2).map((tag) => (
              <TagPill
                key={tag}
                tag={tag}
                size="xs"
                onClick={(cleanTag, e) => {
                  e.stopPropagation();
                  onTagClick?.(cleanTag);
                }}
              />
            ))}
            {item.tags.length > 2 && (
              <span className="text-[11px] tabular-nums text-[var(--text-faint)]">
                +{item.tags.length - 2}
              </span>
            )}
          </div>
        )}

        {/* Dedicated 1-cell grid slot: zero dead width on <640px mobile, tight 120px columnar slot on desktop */}
        <div className="grid shrink-0 items-center justify-items-end">
          <span
            className={[
              'col-start-1 row-start-1 whitespace-nowrap text-[12px] tabular-nums text-[var(--text-faint)] transition-opacity duration-150',
              tagPickerOpen
                ? 'invisible pointer-events-none opacity-0'
                : 'sm:group-hover:invisible sm:group-hover:pointer-events-none sm:group-hover:opacity-0 sm:group-focus-within:invisible sm:group-focus-within:pointer-events-none sm:group-focus-within:opacity-0',
            ].join(' ')}
          >
            {remainingMinutes} min · {isRead ? 'Read' : 'Unread'}
          </span>

          <div
            className={[
              'col-start-1 row-start-1 items-center gap-0 transition-opacity duration-150',
              tagPickerOpen
                ? 'flex visible pointer-events-auto opacity-100'
                : 'hidden sm:flex invisible pointer-events-none opacity-0 group-hover:visible group-hover:pointer-events-auto group-hover:opacity-100 group-focus-within:visible group-focus-within:pointer-events-auto group-focus-within:opacity-100',
            ].join(' ')}
          >
            {onSaveToQueue && (
              <button
                type="button"
                onClick={() => onSaveToQueue(item)}
                aria-label="Save to Queue"
                title="Move to Queue"
                data-testid={`row-save-to-queue-${item.id}`}
                className="flex h-6 w-6 items-center justify-center rounded-md text-[var(--text-primary)] transition-colors hover:bg-[var(--accent-brand)] hover:text-[var(--accent-brand-fg)] focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]"
              >
                <BookmarkPlus className="h-3.5 w-3.5" />
              </button>
            )}
            {onUpdateTags && (
              <>
                <button
                  ref={tagBtnRef}
                  type="button"
                  onClick={(e) => {
                    e.stopPropagation();
                    setTagPickerOpen((v) => !v);
                  }}
                  aria-label="Edit tags"
                  aria-expanded={tagPickerOpen}
                  title="Tags"
                  data-testid={`row-edit-tags-${item.id}`}
                  className={[
                    'flex h-6 w-6 items-center justify-center rounded-md transition-colors focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]',
                    tagPickerOpen || item.tags.length > 0
                      ? 'text-[var(--text-primary)] hover:bg-[var(--bg-control)]'
                      : 'text-[var(--text-muted)] hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]',
                  ].join(' ')}
                >
                  <Tag className="h-3.5 w-3.5" />
                </button>
                <TagPickerPopover
                  open={tagPickerOpen}
                  anchorRef={tagBtnRef}
                  selectedTags={item.tags}
                  availableTags={availableTags}
                  onClose={() => setTagPickerOpen(false)}
                  onChangeTags={(nextTags) => onUpdateTags(item, nextTags)}
                />
              </>
            )}
            {onToggleRead && (
              <button
                type="button"
                onClick={() => onToggleRead(item)}
                aria-label={isRead ? 'Mark as unread' : 'Mark as read'}
                title={isRead ? 'Mark as unread' : 'Mark as read'}
                className="flex h-6 w-6 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)] focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]"
              >
                {isRead ? (
                  <Circle className="h-3.5 w-3.5" />
                ) : (
                  <CheckCircle2 className="h-3.5 w-3.5" />
                )}
              </button>
            )}
            <button
              type="button"
              onClick={() => onToggleFavorite(item)}
              aria-label={item.is_favorite ? 'Remove from favorites' : 'Add to favorites'}
              title={item.is_favorite ? 'Unfavorite' : 'Favorite'}
              className="flex h-6 w-6 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)] focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]"
            >
              <Star
                className={[
                  'h-3.5 w-3.5',
                  item.is_favorite ? 'fill-[var(--text-primary)] text-[var(--text-primary)]' : '',
                ].join(' ')}
              />
            </button>
            <button
              type="button"
              onClick={() => onToggleArchive(item)}
              aria-label={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
              title={item.state === 'archive' ? 'Move to Queue' : 'Archive'}
              className="flex h-6 w-6 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)] focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]"
            >
              {item.state === 'archive' ? (
                <ArchiveRestore className="h-3.5 w-3.5" />
              ) : (
                <Archive className="h-3.5 w-3.5" />
              )}
            </button>
            <button
              type="button"
              onClick={() => onDelete(item)}
              aria-label="Delete item"
              title="Delete"
              className="flex h-6 w-6 items-center justify-center rounded-md text-[var(--text-muted)] transition-colors hover:bg-[var(--status-danger-bg)] hover:text-[var(--status-danger-fg)] focus-visible:outline-2 focus-visible:outline-[var(--accent-link)]"
            >
              <Trash2 className="h-3.5 w-3.5" />
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
