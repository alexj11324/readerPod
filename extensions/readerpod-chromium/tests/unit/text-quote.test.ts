import { describe, expect, it } from 'vitest';
import {
  extractTextQuoteSelector,
  findTextQuoteRange,
  MAX_CONTEXT_CHARS,
} from '../../lib/text-quote';

function mountArticle(html: string): HTMLElement {
  document.body.innerHTML = `<article id="root">${html}</article>`;
  return document.getElementById('root')!;
}

describe('W3C TextQuoteSelector extraction & re-anchoring', () => {
  it('extracts exact quote, bounded prefix/suffix (<=64 chars), and TextPositionSelector across nested inline tags without DOM mutation', () => {
    const root = mountArticle(`
      <p>Before context leads right into <strong>a critical <em>design insight</em></strong> about calm software interfaces that respect reader focus.</p>
    `);
    const snapshotBefore = root.innerHTML;

    const strongNode = root.querySelector('strong')!.firstChild as Text;
    const emNode = root.querySelector('em')!.firstChild as Text;
    const range = document.createRange();
    range.setStart(strongNode, 2); // "critical "
    range.setEnd(emNode, 14); // "design insight"

    const selector = extractTextQuoteSelector(
      range,
      root,
      'https://example.com/calm-interfaces',
    );

    expect(root.innerHTML).toBe(snapshotBefore);
    expect(selector).not.toBeNull();
    expect(selector!.type).toBe('TextQuoteSelector');
    expect(selector!.exact).toBe('critical design insight');
    expect(selector!.prefix.length).toBeLessThanOrEqual(MAX_CONTEXT_CHARS);
    expect(selector!.suffix.length).toBeLessThanOrEqual(MAX_CONTEXT_CHARS);
    expect(selector!.prefix.endsWith('into a ')).toBe(true);
    expect(selector!.suffix.startsWith(' about calm')).toBe(true);
    expect(selector!.end_pos - selector!.start_pos).toBe('critical design insight'.length);
    expect(selector!.page_url).toBe('https://example.com/calm-interfaces');

    // Re-anchor back onto the DOM
    const restored = findTextQuoteRange(root, selector!);
    expect(restored).not.toBeNull();
    expect(restored!.toString()).toBe('critical design insight');
  });

  it('disambiguates duplicate quotes accurately using prefix and suffix context', () => {
    const root = mountArticle(`
      <p id="p1">First section mentions zero DOM mutation in passing.</p>
      <p id="p2">Second section proves zero DOM mutation preserves React hydration cleanly.</p>
    `);

    const restored = findTextQuoteRange(root, {
      exact: 'zero DOM mutation',
      prefix: 'Second section proves ',
      suffix: ' preserves React hydration',
    });

    expect(restored).not.toBeNull();
    expect(restored!.toString()).toBe('zero DOM mutation');
    expect(restored!.startContainer.parentElement?.id).toBe('p2');
  });

  it('re-anchors across changed whitespace and minor editorial edits (fuzzy match) while rejecting unrelated text', () => {
    const root = mountArticle(`
      <p>Modern browsers natively support   the CSS Custom Highlight API\nwithout mutating host DOM nodes.</p>
    `);

    // Collapsed whitespace difference
    const wsRange = findTextQuoteRange(root, {
      exact: 'natively support the CSS Custom Highlight API without mutating',
    });
    expect(wsRange).not.toBeNull();
    expect(wsRange!.toString().replace(/\s+/g, ' ')).toBe(
      'natively support the CSS Custom Highlight API without mutating',
    );

    // Minor editorial typo/change (>=85% similarity)
    const fuzzyRange = findTextQuoteRange(root, {
      exact: 'natively support the CSS Custom Highlight APIs without mutating host DOM node',
      prefix: 'Modern browsers ',
    });
    expect(fuzzyRange).not.toBeNull();
    expect(fuzzyRange!.toString()).toContain('CSS Custom Highlight API');

    // Completely unrelated quote fails closed (null)
    const missing = findTextQuoteRange(root, {
      exact: 'Quantum entanglement in superconducting qubits at millikelvin temperatures',
    });
    expect(missing).toBeNull();
  });

  it('handles CJK and emoji text accurately', () => {
    const root = mountArticle(
      '<p>沉浸式阅读体验✨让长文章的标注与笔记更加轻松自然。</p>',
    );
    const restored = findTextQuoteRange(root, {
      exact: '长文章的标注与笔记',
      prefix: '沉浸式阅读体验✨让',
      suffix: '更加轻松自然',
    });
    expect(restored).not.toBeNull();
    expect(restored!.toString()).toBe('长文章的标注与笔记');
  });
});
