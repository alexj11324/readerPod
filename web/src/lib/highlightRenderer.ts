import type { Annotation, HighlightColor, PresentationStyle, RichSpan } from '../types/api';
import type { ResolvedAnnotationRange } from './utf16';

export interface RenderSegment {
  start: number;
  end: number;
  text: string;
  bold: boolean;
  italic: boolean;
  code: boolean;
  strike: boolean;
  href: string | null;
  highlights: Annotation[];
  primaryHighlight: Annotation | null;
  highlightColor: HighlightColor | null;
  presentationStyle: PresentationStyle | null;
  hasNote: boolean;
}

const SAFE_URL_PROTOCOLS = new Set(['http:', 'https:', 'mailto:']);
const SAFE_HTTP_PROTOCOLS = new Set(['http:', 'https:']);

export function sanitizeLinkHref(rawHref?: string | null): string | null {
  if (!rawHref) return null;
  const trimmed = rawHref.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    return SAFE_URL_PROTOCOLS.has(parsed.protocol) ? parsed.toString() : null;
  } catch {
    return null;
  }
}

/**
 * Strict HTTP(S)-only URL sanitizer for media (`<img>`, video links),
 * preview extraction targets, Open Original links, and Share links.
 * Rejects `mailto:`, `javascript:`, `data:`, `blob:`, `tel:`, and invalid/relative URLs.
 */
export function sanitizeHttpUrl(rawUrl?: string | null): string | null {
  if (!rawUrl) return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    return SAFE_HTTP_PROTOCOLS.has(parsed.protocol) ? parsed.toString() : null;
  } catch {
    return null;
  }
}

/**
 * Partition `plainText` into contiguous, non-overlapping UTF-16 `RenderSegment`s
 * combining `rich_spans` (bold/italic/code/strike/link) and resolved highlights.
 *
 * Implements ADR-0047's 3-way semantic separation:
 * - Plain highlight (`presentationStyle === 'highlight'`, `!hasNote`)
 * - Explicit underline (`presentationStyle === 'underline'`)
 * - Noted highlight (`presentationStyle === 'highlight'`, `hasNote`) -> dotted underline
 *
 * Invariant: `segments.map(s => s.text).join('') === plainText` ALWAYS holds.
 */
export function buildBlockRenderSegments(
  plainText: string,
  richSpans: RichSpan[] = [],
  blockHighlights: ResolvedAnnotationRange[] = [],
): RenderSegment[] {
  const len = plainText.length;
  if (len === 0) return [];

  const validSpans = richSpans.filter(
    (sp) => sp.start >= 0 && sp.end > sp.start && sp.end <= len,
  );
  const validHighlights = blockHighlights.filter(
    (hl) => hl.start >= 0 && hl.end > hl.start && hl.end <= len,
  );

  if (validSpans.length === 0 && validHighlights.length === 0) {
    return [
      {
        start: 0,
        end: len,
        text: plainText,
        bold: false,
        italic: false,
        code: false,
        strike: false,
        href: null,
        highlights: [],
        primaryHighlight: null,
        highlightColor: null,
        presentationStyle: null,
        hasNote: false,
      },
    ];
  }

  const boundarySet = new Set<number>([0, len]);
  for (const sp of validSpans) {
    boundarySet.add(sp.start);
    boundarySet.add(sp.end);
  }
  for (const hl of validHighlights) {
    boundarySet.add(hl.start);
    boundarySet.add(hl.end);
  }

  const boundaries = Array.from(boundarySet).sort((a, b) => a - b);
  const segments: RenderSegment[] = [];

  for (let i = 0; i < boundaries.length - 1; i += 1) {
    const start = boundaries[i];
    const end = boundaries[i + 1];
    if (end <= start) continue;

    let bold = false;
    let italic = false;
    let code = false;
    let strike = false;
    let href: string | null = null;

    for (const sp of validSpans) {
      if (sp.start <= start && sp.end >= end) {
        if (sp.kind === 'bold') bold = true;
        else if (sp.kind === 'italic') italic = true;
        else if (sp.kind === 'code') code = true;
        else if (sp.kind === 'strike') strike = true;
        else if (sp.kind === 'link') {
          const safe = sanitizeLinkHref(sp.href);
          if (safe) href = safe;
        }
      }
    }

    const covering = validHighlights.filter((hl) => hl.start <= start && hl.end >= end);
    covering.sort((a, b) => {
      const spanA = a.end - a.start;
      const spanB = b.end - b.start;
      if (spanA !== spanB) return spanA - spanB;
      return b.annotation.updated_at.localeCompare(a.annotation.updated_at);
    });

    const annotations = covering.map((c) => c.annotation);
    const primary = annotations[0] ?? null;
    const hasNote = annotations.some((a) => a.note_body.trim().length > 0);
    const presentationStyle: PresentationStyle | null = primary
      ? primary.presentation_style === 'underline'
        ? 'underline'
        : 'highlight'
      : null;

    segments.push({
      start,
      end,
      text: plainText.slice(start, end),
      bold,
      italic,
      code,
      strike,
      href,
      highlights: annotations,
      primaryHighlight: primary,
      highlightColor: primary ? primary.color : null,
      presentationStyle,
      hasNote,
    });
  }

  return segments;
}
