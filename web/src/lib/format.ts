import type { Annotation, ArticleSummary, LibraryItem } from '../types/api';

const WORDS_PER_MINUTE = 225;

export function estimateReadingMinutes(article: Pick<ArticleSummary, 'word_count' | 'duration_seconds'>): number {
  if (typeof article.duration_seconds === 'number' && article.duration_seconds > 0) {
    return Math.max(1, Math.round(article.duration_seconds / 60));
  }
  if (!article.word_count || article.word_count <= 0) {
    return 1;
  }
  return Math.max(1, Math.round(article.word_count / WORDS_PER_MINUTE));
}

export function formatPublishYear(publishedAt?: string | null): string | null {
  if (!publishedAt) return null;
  const d = new Date(publishedAt);
  if (Number.isNaN(d.getTime())) return null;
  return String(d.getUTCFullYear());
}

export function formatPublishDate(publishedAt?: string | null): string | null {
  if (!publishedAt) return null;
  const d = new Date(publishedAt);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleDateString('en-US', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    timeZone: 'UTC',
  });
}

export function formatRelativeTime(isoDate?: string | null, nowMs: number = Date.now()): string | null {
  if (!isoDate) return null;
  const parsed = Date.parse(isoDate);
  if (Number.isNaN(parsed)) return null;
  const diffSec = Math.max(0, Math.floor((nowMs - parsed) / 1000));
  if (diffSec < 60) return 'just now';
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m ago`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h ago`;
  const diffDay = Math.floor(diffHr / 24);
  if (diffDay < 14) return `${diffDay}d ago`;
  return formatPublishDate(isoDate);
}

export function formatReadStatus(item: Pick<LibraryItem, 'is_completed' | 'progress_ratio'>): string {
  if (item.is_completed || item.progress_ratio >= 0.98) return 'Read';
  if (item.progress_ratio > 0.02) return `${Math.round(item.progress_ratio * 100)}%`;
  return 'Unread';
}

function extractMonogramInitial(raw?: string | null): string | null {
  if (!raw) return null;
  const cleaned = raw.trim().replace(/^www\./i, '').replace(/^[^\p{L}\p{N}]+/u, '');
  if (!cleaned) return null;
  const firstChar = Array.from(cleaned)[0];
  return firstChar ? firstChar.toUpperCase() : null;
}

export function getDomainMonogram(domain: string, label?: string): string {
  return extractMonogramInitial(label) || extractMonogramInitial(domain) || 'R';
}

const MONOGRAM_PALETTES = [
  'bg-zinc-100 text-zinc-900 ring-1 ring-inset ring-black/[0.07] dark:bg-zinc-800/90 dark:text-zinc-100 dark:ring-white/[0.10]',
  'bg-neutral-100 text-neutral-900 ring-1 ring-inset ring-black/[0.07] dark:bg-neutral-800/90 dark:text-neutral-100 dark:ring-white/[0.10]',
  'bg-stone-100 text-stone-900 ring-1 ring-inset ring-black/[0.07] dark:bg-stone-800/90 dark:text-stone-100 dark:ring-white/[0.10]',
];

export function getDomainMonogramStyle(domain: string): string {
  let hash = 0;
  for (let i = 0; i < domain.length; i += 1) {
    hash = (hash * 31 + domain.charCodeAt(i)) >>> 0;
  }
  return MONOGRAM_PALETTES[hash % MONOGRAM_PALETTES.length];
}

export function exportNotebookMarkdown(
  item: LibraryItem,
  annotations: Annotation[],
): string {
  const lines: string[] = [];
  lines.push(`# ${item.article.title}`);
  lines.push('');
  const meta: string[] = [];
  if (item.article.authors.length > 0) meta.push(`By ${item.article.authors.join(', ')}`);
  meta.push(item.article.source_domain);
  const dateStr = formatPublishDate(item.article.published_at);
  if (dateStr) meta.push(dateStr);
  lines.push(`*${meta.join(' · ')}*`);
  lines.push(`Source: ${item.article.canonical_url}`);
  lines.push('');

  if (item.note.trim()) {
    lines.push('## Article Note');
    lines.push('');
    lines.push(item.note.trim());
    lines.push('');
  }

  if (annotations.length > 0) {
    lines.push('## Highlights');
    lines.push('');
    for (const ann of annotations) {
      const quotedLines = ann.quoted_text
        .split('\n')
        .map((l) => `> ${l}`)
        .join('\n');
      lines.push(quotedLines);
      if (ann.note_body.trim()) {
        lines.push('');
        lines.push(`Note: ${ann.note_body.trim()}`);
      }
      lines.push('');
    }
  }

  return lines.join('\n').trimEnd() + '\n';
}
