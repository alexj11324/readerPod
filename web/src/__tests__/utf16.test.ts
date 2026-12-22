import { describe, expect, it } from 'vitest';
import {
  computeAnnotationProgressPercent,
  computeBlockOffsetFromNode,
  computeSelectionAnchor,
  extractPrefixContext,
  extractSuffixContext,
  resolveBlockHighlights,
  resolveQuoteInText,
} from '../lib/utf16';
import type { Annotation, ContentBlock } from '../types/api';

const SAMPLE_CJK_EMOJI_TEXT = '中文排版 🚀 核心原则与 cafe\u0301 的 说明。';

describe('UTF-16 context & surrogate-pair safety', () => {
  it('computes exact UTF-16 offsets matching evals/markdown-v1-conformance.json (CJK + emoji surrogate + combining accent)', () => {
    // '中文排版 ' = 5, '🚀' = 2 (UTF-16 surrogate pair), ' ' = 1 -> offset 8 for '核心原则'
    expect(SAMPLE_CJK_EMOJI_TEXT.slice(8, 12)).toBe('核心原则');
    expect(SAMPLE_CJK_EMOJI_TEXT.slice(22, 24)).toBe('说明');

    const prefix = extractPrefixContext(SAMPLE_CJK_EMOJI_TEXT, 8, 64);
    const suffix = extractSuffixContext(SAMPLE_CJK_EMOJI_TEXT, 12, 64);
    expect(prefix).toBe('中文排版 🚀 ');
    expect(suffix).toBe('与 cafe\u0301 的 说明。');
  });

  it('never splits a UTF-16 surrogate pair when truncating prefix or suffix to 64 code units', () => {
    // Place an emoji right across the 64-unit boundary
    const text = 'a'.repeat(10) + '🚀' + 'b'.repeat(63) + 'TARGET' + 'c'.repeat(63) + '🎉' + 'd'.repeat(10);
    const targetStart = text.indexOf('TARGET');
    const targetEnd = targetStart + 'TARGET'.length;

    const prefix = extractPrefixContext(text, targetStart, 64);
    const suffix = extractSuffixContext(text, targetEnd, 64);

    // Must not start with a lone low surrogate or end with a lone high surrogate
    expect(prefix.length).toBeLessThanOrEqual(64);
    expect(prefix.charCodeAt(0)).not.toBeGreaterThanOrEqual(0xdc00);
    expect(prefix).toBe('b'.repeat(63));

    expect(suffix.length).toBeLessThanOrEqual(64);
    const lastCode = suffix.charCodeAt(suffix.length - 1);
    expect(lastCode < 0xd800 || lastCode > 0xdbff).toBe(true);
    expect(suffix).toBe('c'.repeat(63));
  });

  it('extracts up to 64 UTF-16 code units cleanly for long ASCII text', () => {
    const longPrefix = 'p'.repeat(100);
    const longSuffix = 's'.repeat(100);
    const full = `${longPrefix}QUOTE${longSuffix}`;
    expect(extractPrefixContext(full, 100)).toBe('p'.repeat(64));
    expect(extractSuffixContext(full, 105)).toBe('s'.repeat(64));
  });
});

describe('DOM Selection -> UTF-16 SelectionAnchor', () => {
  it('computes exact UTF-16 offsets across nested inline spans (bold/link/emoji)', () => {
    const blocks: ContentBlock[] = [
      {
        locator_id: 'blk_v1_0000_0efe878f',
        position: 0,
        block_type: 'paragraph',
        plain_text: SAMPLE_CJK_EMOJI_TEXT,
      },
    ];

    const root = document.createElement('div');
    root.innerHTML =
      '<p data-locator-id="blk_v1_0000_0efe878f"><span data-block-text="true">中文排版 🚀 <strong>核心原则</strong>与 cafe\u0301 的 <a href="https://example.org/cjk">说明</a>。</span></p>';
    document.body.appendChild(root);

    const textRoot = root.querySelector('[data-block-text="true"]')!;
    const strongText = root.querySelector('strong')!.firstChild!;
    const linkText = root.querySelector('a')!.firstChild!;

    expect(computeBlockOffsetFromNode(textRoot, strongText, 0)).toBe(8);
    expect(computeBlockOffsetFromNode(textRoot, strongText, 4)).toBe(12);
    expect(computeBlockOffsetFromNode(textRoot, linkText, 0)).toBe(22);
    expect(computeBlockOffsetFromNode(textRoot, linkText, 2)).toBe(24);

    const range = document.createRange();
    range.setStart(strongText, 0);
    range.setEnd(strongText, 4);
    const selection = window.getSelection()!;
    selection.removeAllRanges();
    selection.addRange(range);

    const anchor = computeSelectionAnchor(selection, root, blocks);
    expect(anchor).not.toBeNull();
    expect(anchor?.start_locator_id).toBe('blk_v1_0000_0efe878f');
    expect(anchor?.end_locator_id).toBe('blk_v1_0000_0efe878f');
    expect(anchor?.start_offset).toBe(8);
    expect(anchor?.end_offset).toBe(12);
    expect(anchor?.quoted_text).toBe('核心原则');
    expect(anchor?.prefix_context).toBe('中文排版 🚀 ');
    expect(anchor?.suffix_context).toBe('与 cafe\u0301 的 说明。');
    expect(anchor?.web_selector).toEqual({
      type: 'TextQuoteSelector',
      exact: '核心原则',
      prefix: '中文排版 🚀 ',
      suffix: '与 cafe\u0301 的 说明。',
    });

    selection.removeAllRanges();
    document.body.removeChild(root);
  });

  it('computes exact multi-block selections across two paragraphs', () => {
    const blocks: ContentBlock[] = [
      {
        locator_id: 'blk_v1_0000_aaaa1111',
        position: 0,
        block_type: 'paragraph',
        plain_text: 'First paragraph ends here.',
      },
      {
        locator_id: 'blk_v1_0001_bbbb2222',
        position: 1,
        block_type: 'paragraph',
        plain_text: 'Second paragraph continues.',
      },
    ];

    const root = document.createElement('div');
    root.innerHTML =
      '<p data-locator-id="blk_v1_0000_aaaa1111"><span data-block-text="true">First paragraph ends here.</span></p>' +
      '<p data-locator-id="blk_v1_0001_bbbb2222"><span data-block-text="true">Second paragraph continues.</span></p>';
    document.body.appendChild(root);

    const p1Text = root.querySelectorAll('[data-block-text="true"]')[0].firstChild!;
    const p2Text = root.querySelectorAll('[data-block-text="true"]')[1].firstChild!;

    const range = document.createRange();
    range.setStart(p1Text, 16); // 'ends here.'
    range.setEnd(p2Text, 16); // 'Second paragraph'
    const selection = window.getSelection()!;
    selection.removeAllRanges();
    selection.addRange(range);

    const anchor = computeSelectionAnchor(selection, root, blocks);
    expect(anchor).not.toBeNull();
    expect(anchor?.start_locator_id).toBe('blk_v1_0000_aaaa1111');
    expect(anchor?.end_locator_id).toBe('blk_v1_0001_bbbb2222');
    expect(anchor?.start_offset).toBe(16);
    expect(anchor?.end_offset).toBe(16);
    expect(anchor?.quoted_text).toBe('ends here.\nSecond paragraph');

    selection.removeAllRanges();
    document.body.removeChild(root);
  });
});

describe('ADR-0047 deterministic highlight resolution', () => {
  const baseAnn = (overrides: Partial<Annotation>): Annotation => ({
    id: 'ann-1',
    library_item_id: 'item-1',
    article_id: 'art-1',
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_v1_0000_11111111',
    end_locator_id: 'blk_v1_0000_11111111',
    start_offset: 0,
    end_offset: 4,
    quoted_text: 'read',
    note_body: '',
    color: 'yellow',
    view_language: 'en',
    view_mode: 'original',
    created_at: '2026-12-20T00:00:00Z',
    updated_at: '2026-12-20T00:00:00Z',
    ...overrides,
  });

  it('fails closed on ambiguous repeated quotes without context (never guesses first match)', () => {
    const text = 'To read well is to think well, and to read deeply is to live twice.';
    expect(resolveQuoteInText(text, 'read', '', '')).toBeNull();
  });

  it('disambiguates repeated quotes using prefix/suffix context', () => {
    const text = 'To read well is to think well, and to read deeply is to live twice.';
    const resolved = resolveQuoteInText(text, 'read', 'and to ', ' deeply');
    expect(resolved).toEqual({
      start: text.lastIndexOf('read'),
      end: text.lastIndexOf('read') + 4,
    });
  });

  it('resolves locator aliases and computes reading progress percentages', () => {
    const blocks: ContentBlock[] = [
      { locator_id: 'blk_v1_0000_new', position: 0, block_type: 'paragraph', plain_text: 'Alpha beta gamma.' },
      { locator_id: 'blk_v1_0001_new', position: 1, block_type: 'paragraph', plain_text: 'Delta epsilon zeta.' },
      { locator_id: 'blk_v1_0002_new', position: 2, block_type: 'paragraph', plain_text: 'Eta theta iota.' },
    ];

    const ann = baseAnn({
      start_locator_id: 'blk_v1_0001_legacy',
      end_locator_id: 'blk_v1_0001_legacy',
      start_offset: 6,
      end_offset: 13,
      quoted_text: 'epsilon',
    });

    const resolved = resolveBlockHighlights(blocks[1], 1, blocks, [ann], {
      blk_v1_0001_legacy: 'blk_v1_0001_new',
    });
    expect(resolved).toHaveLength(1);
    expect(resolved[0].start).toBe(6);
    expect(resolved[0].end).toBe(13);

    expect(
      computeAnnotationProgressPercent(
        baseAnn({ start_locator_id: 'blk_v1_0001_new' }),
        blocks,
      ),
    ).toBe(50);
    expect(computeAnnotationProgressPercent(baseAnn({ start_locator_id: '' }), blocks)).toBeNull();
  });
});
