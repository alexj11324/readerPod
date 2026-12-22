import React from 'react';
import { ExternalLink, Play } from 'lucide-react';
import type { Annotation, ContentBlock } from '../types/api';
import { buildBlockRenderSegments, sanitizeHttpUrl, type RenderSegment } from '../lib/highlightRenderer';
import { resolveBlockHighlights } from '../lib/utf16';

interface BlockRendererProps {
  blocks: ContentBlock[];
  annotations: Annotation[];
  locatorAliases?: Record<string, string>;
  flashingAnnotationId?: string | null;
  onHighlightClick: (annotation: Annotation, rect: DOMRect) => void;
}

function renderStyledSegment(
  seg: RenderSegment,
  key: string,
  flashingAnnotationId: string | null | undefined,
  onHighlightClick: (annotation: Annotation, rect: DOMRect) => void,
): React.ReactNode {
  let inner: React.ReactNode = seg.text;

  if (seg.code) {
    inner = (
      <code className="font-code rounded bg-[var(--bg-subtle)] px-1 py-0.5 text-[0.86em]">
        {inner}
      </code>
    );
  }
  if (seg.strike) {
    inner = <del className="opacity-70">{inner}</del>;
  }
  if (seg.italic) {
    inner = <em>{inner}</em>;
  }
  if (seg.bold) {
    inner = <strong className="font-semibold">{inner}</strong>;
  }
  if (seg.href) {
    inner = (
      <a
        href={seg.href}
        target="_blank"
        rel="noopener noreferrer"
        className="text-[var(--accent-link)] underline decoration-[var(--accent-link)]/45 underline-offset-2 transition-colors hover:decoration-[var(--accent-link)]"
      >
        {inner}
      </a>
    );
  }

  if (seg.primaryHighlight && seg.highlightColor) {
    const primary = seg.primaryHighlight;
    const style = seg.presentationStyle === 'underline' ? 'underline' : 'highlight';
    const isFlashing = flashingAnnotationId === primary.id;
    const classes = [
      'rp-highlight',
      `rp-highlight-style-${style}`,
      `rp-highlight-${seg.highlightColor}`,
      seg.hasNote ? 'rp-highlight-noted' : '',
      isFlashing ? 'rp-highlight-flash' : '',
    ]
      .filter(Boolean)
      .join(' ');

    return (
      <mark
        key={key}
        data-highlight-id={primary.id}
        data-highlight-color={seg.highlightColor}
        data-highlight-style={style}
        data-highlight-noted={seg.hasNote ? 'true' : 'false'}
        className={classes}
        onClick={(e) => {
          const sel = window.getSelection();
          if (sel && !sel.isCollapsed) return;
          e.stopPropagation();
          const rect = (e.currentTarget as HTMLElement).getBoundingClientRect();
          onHighlightClick(primary, rect);
        }}
      >
        {inner}
      </mark>
    );
  }

  return <React.Fragment key={key}>{inner}</React.Fragment>;
}

/**
 * Renders canonical ReaderPod `blocks[]` with exact `data-locator-id` attributes,
 * strict 1:1 UTF-16 `plain_text` fidelity inside `[data-block-text="true"]`,
 * and ADR-0047 3-way highlight semantics.
 */
export function BlockRenderer({
  blocks,
  annotations,
  locatorAliases,
  flashingAnnotationId,
  onHighlightClick,
}: BlockRendererProps) {
  return (
    <div className="space-y-5 text-[var(--reader-ink)]">
      {blocks.map((block, index) => {
        const resolved = resolveBlockHighlights(
          block,
          index,
          blocks,
          annotations,
          locatorAliases,
        );
        const segments = buildBlockRenderSegments(
          block.plain_text,
          block.rich_spans || [],
          resolved,
        );

        const textContent = segments.map((seg, segIdx) =>
          renderStyledSegment(
            seg,
            `${block.locator_id}-${seg.start}-${segIdx}`,
            flashingAnnotationId,
            onHighlightClick,
          ),
        );

        switch (block.block_type) {
          case 'heading': {
            const level = block.level ?? 2;
            const headingClasses =
              level <= 1
                ? 'mt-10 mb-3 text-[1.6em] font-bold leading-[1.22] tracking-[-0.02em]'
                : level === 2
                  ? 'mt-9 mb-2.5 text-[1.32em] font-semibold leading-[1.28] tracking-[-0.018em]'
                  : 'mt-7 mb-2 text-[1.12em] font-semibold leading-[1.35] tracking-[-0.012em]';
            const Tag = level <= 1 ? 'h2' : level === 2 ? 'h2' : level === 3 ? 'h3' : 'h4';
            return (
              <Tag
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className={headingClasses}
              >
                <span data-block-text="true">{textContent}</span>
              </Tag>
            );
          }

          case 'blockquote':
            return (
              <blockquote
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-6 rounded-r-xl border-l-[3px] border-[var(--accent-link)]/55 bg-[var(--bg-subtle)]/70 py-3 pl-5 pr-4 italic text-[var(--text-secondary)]"
              >
                <span data-block-text="true">{textContent}</span>
              </blockquote>
            );

          case 'list_item': {
            const depth = Math.max(1, Math.min(4, block.level ?? 1));
            const paddingLeft = `${(depth - 1) * 1.25 + 1.25}rem`;
            return (
              <div
                key={block.locator_id}
                data-locator-id={block.locator_id}
                style={{ paddingLeft }}
                className="relative my-2"
              >
                <span
                  aria-hidden="true"
                  className="pointer-events-none absolute left-0 top-[0.65em] h-1.5 w-1.5 rounded-full bg-[var(--text-faint)]"
                  style={{ left: `${(depth - 1) * 1.25 + 0.25}rem` }}
                />
                <span data-block-text="true">{textContent}</span>
              </div>
            );
          }

          case 'code':
            return (
              <pre
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-6 overflow-x-auto rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)] p-4 text-[0.84em] leading-relaxed"
              >
                <code className="font-code" data-block-text="true">
                  {textContent}
                </code>
              </pre>
            );

          case 'formula':
            return (
              <div
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="font-code my-6 overflow-x-auto rounded-xl bg-[var(--bg-subtle)] px-4 py-3 text-center text-[0.92em]"
              >
                <span data-block-text="true">{textContent}</span>
              </div>
            );

          case 'table':
            return (
              <div
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-6 overflow-x-auto rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/50 p-4 font-code text-[0.82em] leading-relaxed whitespace-pre-wrap"
              >
                <span data-block-text="true">{textContent}</span>
              </div>
            );

          case 'image':
          case 'cover': {
            const safeMediaSrc = sanitizeHttpUrl(block.media_ref);
            return (
              <figure
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-7"
              >
                {safeMediaSrc && (
                  <img
                    src={safeMediaSrc}
                    alt={block.plain_text || ''}
                    referrerPolicy="no-referrer"
                    loading="lazy"
                    className="mx-auto block max-h-[460px] w-auto max-w-full rounded-xl border border-[var(--border-hairline)] object-contain"
                  />
                )}
                {block.plain_text && (
                  <figcaption className="mt-2.5 text-center font-ui text-xs text-[var(--text-muted)]">
                    <span data-block-text="true">{textContent}</span>
                  </figcaption>
                )}
              </figure>
            );
          }

          case 'divider':
            return (
              <hr
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-8 border-0 border-t border-[var(--border-hairline)]"
              />
            );

          case 'video': {
            const safeVideoUrl = sanitizeHttpUrl(block.media_ref);
            return (
              <div
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-6 flex items-center justify-between gap-3 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/70 px-4 py-3 font-ui text-[13px] text-[var(--text-secondary)]"
              >
                <span className="flex min-w-0 items-center gap-2.5">
                  <span
                    aria-hidden="true"
                    className="flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-card)] text-[var(--accent-link)] ring-1 ring-[var(--border-hairline)]"
                  >
                    <Play className="h-3.5 w-3.5 fill-current" />
                  </span>
                  <span className="truncate font-medium text-[var(--text-primary)]" data-block-text="true">
                    {textContent}
                  </span>
                </span>
                {safeVideoUrl && (
                  <a
                    href={safeVideoUrl}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="inline-flex shrink-0 items-center gap-1 text-xs font-semibold text-[var(--accent-link)] hover:underline"
                  >
                    Watch
                    <ExternalLink className="h-3 w-3" />
                  </a>
                )}
              </div>
            );
          }

          case 'tweet':
            return (
              <div
                key={block.locator_id}
                data-locator-id={block.locator_id}
                className="my-6 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-subtle)]/60 p-4 text-[0.94em]"
              >
                <span data-block-text="true">{textContent}</span>
              </div>
            );

          case 'paragraph':
          default:
            return (
              <p
                key={block.locator_id}
                data-locator-id={block.locator_id}
              >
                <span data-block-text="true">{textContent}</span>
              </p>
            );
        }
      })}
    </div>
  );
}
