import { describe, expect, it, vi } from 'vitest';
import { render } from '@testing-library/react';
import { buildBlockRenderSegments, sanitizeHttpUrl, sanitizeLinkHref } from '../lib/highlightRenderer';
import { BlockRenderer } from '../components/BlockRenderer';
import type { Annotation, ContentBlock, RichSpan } from '../types/api';

function makeAnnotation(overrides: Partial<Annotation>): Annotation {
  return {
    id: 'ann-1',
    library_item_id: 'item-1',
    article_id: 'art-1',
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0000_11111111',
    end_locator_id: 'blk_v1_0000_11111111',
    start_offset: 0,
    end_offset: 10,
    quoted_text: 'Modern rea',
    note_body: '',
    color: 'yellow',
    presentation_style: 'highlight',
    view_language: 'en',
    view_mode: 'original',
    created_at: '2026-12-20T00:00:00Z',
    updated_at: '2026-12-20T00:00:00Z',
    ...overrides,
  };
}

describe('buildBlockRenderSegments', () => {
  it('preserves exact plainText concatenation across overlapping & adjacent highlights and rich_spans', () => {
    const text = 'Modern reading requires clarity, restraint, and focus.';
    const richSpans: RichSpan[] = [
      { start: 24, end: 31, kind: 'bold', href: null },
      { start: 48, end: 53, kind: 'link', href: 'https://getreaderpod.app' },
    ];
    const hl1 = makeAnnotation({
      id: 'hl-wide',
      start_offset: 7,
      end_offset: 31,
      quoted_text: 'reading requires clarity',
      note_body: '',
      color: 'yellow',
    });
    const hl2 = makeAnnotation({
      id: 'hl-narrow-noted',
      start_offset: 24,
      end_offset: 42,
      quoted_text: 'clarity, restraint',
      note_body: 'Core design principle',
      color: 'blue',
    });
    const hl3 = makeAnnotation({
      id: 'hl-adjacent',
      start_offset: 42,
      end_offset: 53,
      quoted_text: ', and focus',
      note_body: '',
      color: 'green',
      presentation_style: 'underline',
    });

    const segments = buildBlockRenderSegments(text, richSpans, [
      { annotation: hl1, start: 7, end: 31 },
      { annotation: hl2, start: 24, end: 42 },
      { annotation: hl3, start: 42, end: 53 },
    ]);

    expect(segments.map((s) => s.text).join('')).toBe(text);

    const claritySeg = segments.find((s) => s.text === 'clarity');
    expect(claritySeg?.bold).toBe(true);
    expect(claritySeg?.primaryHighlight?.id).toBe('hl-narrow-noted');
    expect(claritySeg?.hasNote).toBe(true);
    expect(claritySeg?.presentationStyle).toBe('highlight');

    const plainSeg = segments.find((s) => s.text === 'reading requires ');
    expect(plainSeg?.primaryHighlight?.id).toBe('hl-wide');
    expect(plainSeg?.hasNote).toBe(false);

    const focusSeg = segments.find((s) => s.text === 'focus');
    expect(focusSeg?.href).toBe('https://getreaderpod.app/');
    expect(focusSeg?.highlightColor).toBe('green');
    expect(focusSeg?.presentationStyle).toBe('underline');
  });

  it('blocks unsafe javascript: and data: links while permitting https/http/mailto', () => {
    expect(sanitizeLinkHref('javascript:alert(1)')).toBeNull();
    expect(sanitizeLinkHref('data:text/html,<script>alert(1)</script>')).toBeNull();
    expect(sanitizeLinkHref('https://getreaderpod.app/docs')).toBe('https://getreaderpod.app/docs');
    expect(sanitizeLinkHref('mailto:hello@getreaderpod.app')).toBe('mailto:hello@getreaderpod.app');
  });

  it('sanitizeHttpUrl strictly permits http/https only and rejects mailto/javascript/data/blob/relative URLs', () => {
    expect(sanitizeHttpUrl('https://cdn.example.org/photo.jpg')).toBe(
      'https://cdn.example.org/photo.jpg',
    );
    expect(sanitizeHttpUrl('http://example.org/watch?v=1')).toBe('http://example.org/watch?v=1');
    expect(sanitizeHttpUrl('mailto:hello@getreaderpod.app')).toBeNull();
    expect(sanitizeHttpUrl('javascript:alert(1)')).toBeNull();
    expect(sanitizeHttpUrl('data:image/svg+xml,<svg/>')).toBeNull();
    expect(sanitizeHttpUrl('blob:https://example.org/abc')).toBeNull();
    expect(sanitizeHttpUrl('/relative/path.png')).toBeNull();
  });
});

describe('BlockRenderer ADR-0047 3-way semantic separation & DOM fidelity', () => {
  it('renders plain highlight (no underline), noted highlight (dotted underline), explicit underline (solid, no fill), and no-referrer images', () => {
    const blocks: ContentBlock[] = [
      {
        locator_id: 'blk_v1_0000_para1',
        position: 0,
        block_type: 'paragraph',
        plain_text: 'Plain highlight, noted highlight, and explicit underline.',
      },
      {
        locator_id: 'blk_v1_0001_img1',
        position: 1,
        block_type: 'image',
        plain_text: 'Editorial figure caption',
        media_ref: 'https://cdn.example.org/photo.jpg',
      },
    ];

    const annotations: Annotation[] = [
      makeAnnotation({
        id: 'hl-plain',
        start_locator_id: 'blk_v1_0000_para1',
        end_locator_id: 'blk_v1_0000_para1',
        start_offset: 0,
        end_offset: 15,
        quoted_text: 'Plain highlight',
        note_body: '',
        color: 'yellow',
        presentation_style: 'highlight',
      }),
      makeAnnotation({
        id: 'hl-noted',
        start_locator_id: 'blk_v1_0000_para1',
        end_locator_id: 'blk_v1_0000_para1',
        start_offset: 17,
        end_offset: 32,
        quoted_text: 'noted highlight',
        note_body: 'Remember this quote',
        color: 'blue',
        presentation_style: 'highlight',
      }),
      makeAnnotation({
        id: 'hl-underline',
        start_locator_id: 'blk_v1_0000_para1',
        end_locator_id: 'blk_v1_0000_para1',
        start_offset: 38,
        end_offset: 56,
        quoted_text: 'explicit underline',
        note_body: '',
        color: 'pink',
        presentation_style: 'underline',
      }),
    ];

    const { container } = render(
      <BlockRenderer
        blocks={blocks}
        annotations={annotations}
        onHighlightClick={vi.fn()}
      />,
    );

    const paraEl = container.querySelector('[data-locator-id="blk_v1_0000_para1"]');
    expect(paraEl?.querySelector('[data-block-text="true"]')?.textContent).toBe(
      'Plain highlight, noted highlight, and explicit underline.',
    );

    const plainMark = container.querySelector('[data-highlight-id="hl-plain"]');
    expect(plainMark?.className).toContain('rp-highlight-style-highlight');
    expect(plainMark?.className).toContain('rp-highlight-yellow');
    expect(plainMark?.className).not.toContain('rp-highlight-noted');
    expect(plainMark?.getAttribute('data-highlight-style')).toBe('highlight');

    const notedMark = container.querySelector('[data-highlight-id="hl-noted"]');
    expect(notedMark?.className).toContain('rp-highlight-style-highlight');
    expect(notedMark?.className).toContain('rp-highlight-blue');
    expect(notedMark?.className).toContain('rp-highlight-noted');
    expect(notedMark?.getAttribute('data-highlight-noted')).toBe('true');

    const underlineMark = container.querySelector('[data-highlight-id="hl-underline"]');
    expect(underlineMark?.className).toContain('rp-highlight-style-underline');
    expect(underlineMark?.className).toContain('rp-highlight-pink');
    expect(underlineMark?.getAttribute('data-highlight-style')).toBe('underline');

    const img = container.querySelector('img');
    expect(img?.getAttribute('referrerpolicy')).toBe('no-referrer');
  });

  it('rejects mailto:, javascript:, data:, and blob: media_ref values on image, cover, and video blocks', () => {
    const blocks: ContentBlock[] = [
      {
        locator_id: 'blk_img_data',
        position: 0,
        block_type: 'image',
        plain_text: 'Data URI image',
        media_ref: 'data:image/svg+xml,<svg onload=alert(1)/>',
      },
      {
        locator_id: 'blk_img_js',
        position: 1,
        block_type: 'cover',
        plain_text: 'JS URI cover',
        media_ref: 'javascript:alert(1)',
      },
      {
        locator_id: 'blk_img_blob',
        position: 2,
        block_type: 'image',
        plain_text: 'Blob URI image',
        media_ref: 'blob:https://example.org/123',
      },
      {
        locator_id: 'blk_vid_mailto',
        position: 3,
        block_type: 'video',
        plain_text: 'Malicious video',
        media_ref: 'mailto:evil@example.com',
      },
      {
        locator_id: 'blk_vid_js',
        position: 4,
        block_type: 'video',
        plain_text: 'JS video',
        media_ref: 'javascript:alert(1)',
      },
      {
        locator_id: 'blk_vid_ok',
        position: 5,
        block_type: 'video',
        plain_text: 'Valid YouTube video',
        media_ref: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      },
    ];

    const { container } = render(
      <BlockRenderer blocks={blocks} annotations={[]} onHighlightClick={vi.fn()} />,
    );

    // Zero unsafe images rendered
    expect(container.querySelectorAll('img')).toHaveLength(0);

    // Only the strict https video renders a Watch link; mailto/javascript video blocks render no anchor
    const links = Array.from(container.querySelectorAll('a'));
    expect(links).toHaveLength(1);
    expect(links[0].getAttribute('href')).toBe('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
  });
});
