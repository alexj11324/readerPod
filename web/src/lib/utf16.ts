import type { Annotation, ContentBlock, TextQuoteSelector } from '../types/api';

const MAX_CONTEXT_UTF16_UNITS = 64;

export function isHighSurrogate(codeUnit: number): boolean {
  return codeUnit >= 0xd800 && codeUnit <= 0xdbff;
}

export function isLowSurrogate(codeUnit: number): boolean {
  return codeUnit >= 0xdc00 && codeUnit <= 0xdfff;
}

/**
 * Clamp a UTF-16 boundary index so it never splits a surrogate pair (e.g. emoji or CJK Ext B).
 */
export function clampUtf16Start(text: string, index: number): number {
  let idx = Math.max(0, Math.min(text.length, index));
  if (idx > 0 && idx < text.length && isLowSurrogate(text.charCodeAt(idx)) && isHighSurrogate(text.charCodeAt(idx - 1))) {
    idx += 1;
  }
  return idx;
}

export function clampUtf16End(text: string, index: number): number {
  let idx = Math.max(0, Math.min(text.length, index));
  if (idx > 0 && idx < text.length && isHighSurrogate(text.charCodeAt(idx - 1)) && isLowSurrogate(text.charCodeAt(idx))) {
    idx -= 1;
  }
  return idx;
}

/**
 * Extract up to `maxUnits` UTF-16 code units preceding `startOffset` without splitting surrogate pairs.
 */
export function extractPrefixContext(
  text: string,
  startOffset: number,
  maxUnits: number = MAX_CONTEXT_UTF16_UNITS,
): string {
  const safeEnd = clampUtf16End(text, startOffset);
  if (safeEnd <= 0 || maxUnits <= 0) return '';
  const rawStart = Math.max(0, safeEnd - maxUnits);
  const safeStart = clampUtf16Start(text, rawStart);
  return text.slice(safeStart, safeEnd);
}

/**
 * Extract up to `maxUnits` UTF-16 code units following `endOffset` without splitting surrogate pairs.
 */
export function extractSuffixContext(
  text: string,
  endOffset: number,
  maxUnits: number = MAX_CONTEXT_UTF16_UNITS,
): string {
  const safeStart = clampUtf16Start(text, endOffset);
  if (safeStart >= text.length || maxUnits <= 0) return '';
  const rawEnd = Math.min(text.length, safeStart + maxUnits);
  const safeEnd = clampUtf16End(text, rawEnd);
  return text.slice(safeStart, safeEnd);
}

/**
 * Return exact UTF-16 offset of (targetNode, targetOffset) relative to `blockTextRoot`.
 * Because DOM Text.data.length and JS String indexing are both UTF-16 code units,
 * summing preceding Text nodes yields exact parity with Swift NSRange / Python utf-16-le offsets.
 */
export function computeBlockOffsetFromNode(
  blockTextRoot: Node,
  targetNode: Node,
  targetOffset: number,
): number {
  if (targetNode === blockTextRoot && targetNode.nodeType === Node.ELEMENT_NODE) {
    // targetOffset is a child index inside blockTextRoot
    let offset = 0;
    const children = blockTextRoot.childNodes;
    const limit = Math.min(targetOffset, children.length);
    for (let i = 0; i < limit; i += 1) {
      offset += (children[i].textContent || '').length;
    }
    return offset;
  }

  let total = 0;
  let found = false;

  function walk(node: Node): void {
    if (found) return;
    if (node === targetNode) {
      if (node.nodeType === Node.TEXT_NODE) {
        total += Math.max(0, Math.min((node.textContent || '').length, targetOffset));
      } else {
        const children = node.childNodes;
        const limit = Math.min(targetOffset, children.length);
        for (let i = 0; i < limit; i += 1) {
          total += (children[i].textContent || '').length;
        }
      }
      found = true;
      return;
    }

    if (node.nodeType === Node.TEXT_NODE) {
      total += (node.textContent || '').length;
      return;
    }

    const children = node.childNodes;
    for (let i = 0; i < children.length; i += 1) {
      walk(children[i]);
      if (found) return;
    }
  }

  walk(blockTextRoot);
  return total;
}

export interface SelectionAnchor {
  start_locator_id: string;
  end_locator_id: string;
  start_offset: number;
  end_offset: number;
  quoted_text: string;
  prefix_context: string;
  suffix_context: string;
  web_selector: TextQuoteSelector;
  rect: {
    top: number;
    left: number;
    right: number;
    bottom: number;
    width: number;
    height: number;
  };
}

function findBlockContainer(node: Node | null, articleRoot: HTMLElement): HTMLElement | null {
  let current: Node | null = node;
  while (current && current !== articleRoot) {
    if (current instanceof HTMLElement && current.dataset.locatorId) {
      return current;
    }
    current = current.parentNode;
  }
  return null;
}

function getBlockTextRoot(blockEl: HTMLElement): HTMLElement {
  return blockEl.querySelector<HTMLElement>('[data-block-text="true"]') ?? blockEl;
}

/**
 * Compute canonical UTF-16 anchor + prefix/suffix context + W3C TextQuoteSelector
 * from a live browser `Selection` inside the Editorial Reader.
 */
export function computeSelectionAnchor(
  selection: Selection,
  articleRoot: HTMLElement,
  blocks: ContentBlock[],
): SelectionAnchor | null {
  if (!selection || selection.rangeCount === 0 || selection.isCollapsed) {
    return null;
  }

  const range = selection.getRangeAt(0);
  if (!articleRoot.contains(range.commonAncestorContainer)) {
    return null;
  }

  const startBlockEl = findBlockContainer(range.startContainer, articleRoot);
  const endBlockEl = findBlockContainer(range.endContainer, articleRoot);
  if (!startBlockEl || !endBlockEl) {
    return null;
  }

  const startLocatorId = startBlockEl.dataset.locatorId;
  const endLocatorId = endBlockEl.dataset.locatorId;
  if (!startLocatorId || !endLocatorId) {
    return null;
  }

  const blockIndexById = new Map<string, number>();
  blocks.forEach((b, idx) => blockIndexById.set(b.locator_id, idx));

  const startIdx = blockIndexById.get(startLocatorId);
  const endIdx = blockIndexById.get(endLocatorId);
  if (startIdx === undefined || endIdx === undefined || endIdx < startIdx) {
    return null;
  }

  const startBlock = blocks[startIdx];
  const endBlock = blocks[endIdx];
  const startTextRoot = getBlockTextRoot(startBlockEl);
  const endTextRoot = getBlockTextRoot(endBlockEl);

  const rawStartOffset = computeBlockOffsetFromNode(
    startTextRoot,
    range.startContainer,
    range.startOffset,
  );
  const rawEndOffset = computeBlockOffsetFromNode(
    endTextRoot,
    range.endContainer,
    range.endOffset,
  );

  const startOffset = clampUtf16Start(startBlock.plain_text, rawStartOffset);
  const endOffset = clampUtf16End(endBlock.plain_text, rawEndOffset);

  let quotedText = '';
  if (startIdx === endIdx) {
    if (endOffset <= startOffset) return null;
    quotedText = startBlock.plain_text.slice(startOffset, endOffset);
  } else {
    const parts: string[] = [];
    parts.push(startBlock.plain_text.slice(startOffset));
    for (let i = startIdx + 1; i < endIdx; i += 1) {
      if (blocks[i].plain_text) {
        parts.push(blocks[i].plain_text);
      }
    }
    parts.push(endBlock.plain_text.slice(0, endOffset));
    quotedText = parts.join('\n');
  }

  if (!quotedText.trim()) {
    return null;
  }

  const prefixContext = extractPrefixContext(startBlock.plain_text, startOffset);
  const suffixContext = extractSuffixContext(endBlock.plain_text, endOffset);

  const clientRect =
    typeof range.getBoundingClientRect === 'function'
      ? range.getBoundingClientRect()
      : { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 };
  return {
    start_locator_id: startLocatorId,
    end_locator_id: endLocatorId,
    start_offset: startOffset,
    end_offset: endOffset,
    quoted_text: quotedText,
    prefix_context: prefixContext,
    suffix_context: suffixContext,
    web_selector: {
      type: 'TextQuoteSelector',
      exact: quotedText,
      prefix: prefixContext,
      suffix: suffixContext,
    },
    rect: {
      top: clientRect.top,
      left: clientRect.left,
      right: clientRect.right,
      bottom: clientRect.bottom,
      width: clientRect.width,
      height: clientRect.height,
    },
  };
}

/**
 * Find all non-overlapping UTF-16 occurrence start indices of `needle` inside `haystack`.
 */
function findAllOccurrences(haystack: string, needle: string, caseInsensitive = false): number[] {
  if (!needle) return [];
  const source = caseInsensitive ? haystack.toLowerCase() : haystack;
  const target = caseInsensitive ? needle.toLowerCase() : needle;
  const hits: number[] = [];
  let pos = 0;
  while (pos <= source.length - target.length) {
    const idx = source.indexOf(target, pos);
    if (idx === -1) break;
    hits.push(idx);
    pos = idx + Math.max(1, target.length);
  }
  return hits;
}

function scoreContextMatch(
  text: string,
  candidateStart: number,
  candidateEnd: number,
  prefix: string,
  suffix: string,
): number {
  let score = 0;
  if (prefix) {
    const actualPrefix = text.slice(Math.max(0, candidateStart - prefix.length), candidateStart);
    if (actualPrefix === prefix) {
      score += prefix.length * 2;
    } else {
      // Suffix overlap of prefix
      let matched = 0;
      const minLen = Math.min(actualPrefix.length, prefix.length);
      for (let i = 1; i <= minLen; i += 1) {
        if (actualPrefix[actualPrefix.length - i] === prefix[prefix.length - i]) {
          matched += 1;
        } else {
          break;
        }
      }
      score += matched;
    }
  }
  if (suffix) {
    const actualSuffix = text.slice(candidateEnd, Math.min(text.length, candidateEnd + suffix.length));
    if (actualSuffix === suffix) {
      score += suffix.length * 2;
    } else {
      let matched = 0;
      const minLen = Math.min(actualSuffix.length, suffix.length);
      for (let i = 0; i < minLen; i += 1) {
        if (actualSuffix[i] === suffix[i]) {
          matched += 1;
        } else {
          break;
        }
      }
      score += matched;
    }
  }
  return score;
}

/**
 * Deterministic ADR-0047 fail-closed quote resolution inside a single block.
 * Never silently falls back to the first match on ambiguous duplicates,
 * and never expands to the whole paragraph.
 */
export function resolveQuoteInText(
  plainText: string,
  quotedText: string,
  prefixContext = '',
  suffixContext = '',
  hintStartOffset?: number,
): { start: number; end: number } | null {
  if (!quotedText || !plainText) return null;

  let hits = findAllOccurrences(plainText, quotedText, false);
  if (hits.length === 0) {
    hits = findAllOccurrences(plainText, quotedText, true);
  }
  if (hits.length === 0) return null;

  if (hits.length === 1) {
    const start = hits[0];
    return { start, end: start + quotedText.length };
  }

  // Multiple occurrences: disambiguate strictly via prefix/suffix context
  if (!prefixContext && !suffixContext) {
    return null;
  }

  const scored = hits.map((start) => {
    const end = start + quotedText.length;
    const score = scoreContextMatch(plainText, start, end, prefixContext, suffixContext);
    const distance =
      typeof hintStartOffset === 'number' ? Math.abs(start - hintStartOffset) : Number.MAX_SAFE_INTEGER;
    return { start, end, score, distance };
  });

  scored.sort((a, b) => {
    if (b.score !== a.score) return b.score - a.score;
    return a.distance - b.distance;
  });

  const best = scored[0];
  const second = scored[1];
  if (best.score <= 0) return null;
  if (second && second.score === best.score && second.distance === best.distance) {
    return null;
  }
  return { start: best.start, end: best.end };
}

export interface ResolvedAnnotationRange {
  annotation: Annotation;
  start: number;
  end: number;
}

/**
 * Resolve all highlights that cover `block` (index `blockIndex`), returning UTF-16 `[start, end)` ranges.
 * Supports:
 * - Single-block exact UTF-16 offset annotations
 * - Multi-block annotations spanning `[start_locator_id .. end_locator_id]`
 * - Context-disambiguated re-anchoring if offsets drifted
 * - Locator alias resolution from `sidecar.locator_aliases`
 */
export function resolveBlockHighlights(
  block: ContentBlock,
  blockIndex: number,
  blocks: ContentBlock[],
  annotations: Annotation[],
  locatorAliases?: Record<string, string>,
): ResolvedAnnotationRange[] {
  const resolveAlias = (loc: string): string => {
    if (!loc || !locatorAliases) return loc;
    let cur = loc;
    for (let hop = 0; hop < 8; hop += 1) {
      const next = locatorAliases[cur];
      if (!next || next === cur) break;
      cur = next;
    }
    return cur;
  };

  const blockIndexById = new Map<string, number>();
  blocks.forEach((b, idx) => blockIndexById.set(b.locator_id, idx));

  const results: ResolvedAnnotationRange[] = [];
  const textLen = block.plain_text.length;

  for (const ann of annotations) {
    if (!ann.start_locator_id) {
      // Unresolved open-web highlight (no locator_id yet): try strict unique match across whole article?
      // Per ADR-0047 & spec, keep unresolved open-web highlights in Notebook Drawer with "Open Web" pill
      // unless exact unique quote matches across the entire article.
      if (ann.quoted_text && block.plain_text.includes(ann.quoted_text)) {
        // Verify uniqueness across ALL blocks before anchoring in-article
        let totalMatches = 0;
        for (const candidateBlock of blocks) {
          totalMatches += findAllOccurrences(candidateBlock.plain_text, ann.quoted_text).length;
          if (totalMatches > 1) break;
        }
        if (totalMatches === 1) {
          const hit = block.plain_text.indexOf(ann.quoted_text);
          if (hit >= 0) {
            results.push({ annotation: ann, start: hit, end: hit + ann.quoted_text.length });
          }
        }
      }
      continue;
    }

    const startLoc = resolveAlias(ann.start_locator_id);
    const endLoc = resolveAlias(ann.end_locator_id || ann.start_locator_id);
    const startIdx = blockIndexById.get(startLoc);
    const endIdx = blockIndexById.get(endLoc);

    if (startIdx === undefined || endIdx === undefined) continue;
    if (blockIndex < startIdx || blockIndex > endIdx) continue;

    if (startIdx === endIdx) {
      // Single-block annotation
      const validBounds =
        ann.start_offset >= 0 &&
        ann.end_offset > ann.start_offset &&
        ann.end_offset <= textLen;

      if (validBounds) {
        const sliced = block.plain_text.slice(ann.start_offset, ann.end_offset);
        if (!ann.quoted_text || sliced === ann.quoted_text) {
          results.push({ annotation: ann, start: ann.start_offset, end: ann.end_offset });
          continue;
        }
      }

      // Context-disambiguated re-anchoring when offsets drifted
      const webSelector = ann.web_selector as TextQuoteSelector | undefined;
      const prefix = ann.prefix_context || webSelector?.prefix || '';
      const suffix = ann.suffix_context || webSelector?.suffix || '';
      const fallback = resolveQuoteInText(
        block.plain_text,
        ann.quoted_text,
        prefix,
        suffix,
        ann.start_offset,
      );
      if (fallback) {
        results.push({ annotation: ann, start: fallback.start, end: fallback.end });
      }
    } else {
      // Multi-block annotation
      if (blockIndex === startIdx) {
        const start = Math.max(0, Math.min(textLen, ann.start_offset));
        if (textLen > start) {
          results.push({ annotation: ann, start, end: textLen });
        }
      } else if (blockIndex === endIdx) {
        const end = Math.max(0, Math.min(textLen, ann.end_offset));
        if (end > 0) {
          results.push({ annotation: ann, start: 0, end });
        }
      } else if (textLen > 0) {
        results.push({ annotation: ann, start: 0, end: textLen });
      }
    }
  }

  return results;
}

/**
 * Compute reading progress percentage (0..100) for an annotation based on its start block position.
 */
export function computeAnnotationProgressPercent(
  annotation: Annotation,
  blocks: ContentBlock[],
): number | null {
  if (!annotation.start_locator_id || blocks.length === 0) {
    return null;
  }
  const idx = blocks.findIndex((b) => b.locator_id === annotation.start_locator_id);
  if (idx === -1) return null;
  if (blocks.length === 1) return 0;
  return Math.round((idx / (blocks.length - 1)) * 100);
}
