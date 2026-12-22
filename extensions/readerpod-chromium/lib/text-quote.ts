import type { TextQuoteWebSelector } from './types';

export const MAX_CONTEXT_CHARS = 64;
const EXTENSION_UI_HOST_ID = 'readerpod-ext-ui-root';
const IGNORED_ANCESTOR_TAGS = new Set([
  'SCRIPT',
  'STYLE',
  'NOSCRIPT',
  'TEMPLATE',
  'TEXTAREA',
  'IFRAME',
  'OBJECT',
]);

export interface TextSegment {
  node: Text;
  start: number;
  end: number;
}

export interface DocumentTextIndex {
  text: string;
  segments: TextSegment[];
}

function isIgnoredElement(el: Element | null): boolean {
  let curr = el;
  while (curr) {
    if (curr.id === EXTENSION_UI_HOST_ID) return true;
    if (IGNORED_ANCESTOR_TAGS.has(curr.tagName)) return true;
    curr = curr.parentElement;
  }
  return false;
}

/**
 * Walk visible text nodes under `root` in document order without modifying the DOM.
 */
export function buildDocumentTextIndex(root: Node): DocumentTextIndex {
  const segments: TextSegment[] = [];
  let text = '';

  const walk = (node: Node): void => {
    if (node.nodeType === 1 /* ELEMENT_NODE */) {
      const el = node as Element;
      if (el.id === EXTENSION_UI_HOST_ID || IGNORED_ANCESTOR_TAGS.has(el.tagName)) {
        return;
      }
      for (let child = el.firstChild; child; child = child.nextSibling) {
        walk(child);
      }
      return;
    }

    if (node.nodeType === 3 /* TEXT_NODE */) {
      const val = node.nodeValue ?? '';
      if (val.length === 0) return;
      if (isIgnoredElement(node.parentElement)) return;
      const start = text.length;
      text += val;
      segments.push({ node: node as Text, start, end: text.length });
    }
  };

  walk(root);
  return { text, segments };
}

/**
 * Resolve a flat character offset inside `DocumentTextIndex` to `(Text, localOffset)`.
 */
export function resolveOffsetToNode(
  index: DocumentTextIndex,
  charOffset: number,
  isEnd: boolean,
): { node: Text; offset: number } | null {
  const { segments } = index;
  if (segments.length === 0) return null;

  const clamped = Math.max(0, Math.min(charOffset, index.text.length));
  let lo = 0;
  let hi = segments.length - 1;

  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const seg = segments[mid];
    if (!seg) break;
    if (isEnd) {
      if (clamped > seg.start && clamped <= seg.end) {
        return { node: seg.node, offset: clamped - seg.start };
      }
      if (clamped <= seg.start) {
        hi = mid - 1;
      } else {
        lo = mid + 1;
      }
    } else {
      if (clamped >= seg.start && clamped < seg.end) {
        return { node: seg.node, offset: clamped - seg.start };
      }
      if (clamped < seg.start) {
        hi = mid - 1;
      } else {
        lo = mid + 1;
      }
    }
  }

  const fallback = clamped === 0 ? segments[0] : segments[segments.length - 1];
  if (!fallback) return null;
  return {
    node: fallback.node,
    offset: Math.max(0, Math.min(clamped - fallback.start, fallback.end - fallback.start)),
  };
}

/**
 * Convert a DOM `(node, offset)` boundary into a flat offset in `DocumentTextIndex`.
 */
function boundaryToFlatOffset(
  index: DocumentTextIndex,
  container: Node,
  offset: number,
): number | null {
  if (container.nodeType === 3 /* TEXT_NODE */) {
    const seg = index.segments.find((s) => s.node === container);
    if (!seg) return null;
    return seg.start + Math.max(0, Math.min(offset, seg.end - seg.start));
  }

  // Element boundary: find the first text segment at or after childNodes[offset]
  const doc = container.ownerDocument ?? (container as Document);
  const probe = doc.createRange();
  try {
    probe.setStart(container, offset);
    probe.collapse(true);
  } catch {
    return null;
  }

  for (const seg of index.segments) {
    const segRange = doc.createRange();
    segRange.selectNodeContents(seg.node);
    if (probe.compareBoundaryPoints(Range.START_TO_START, segRange) <= 0) {
      return seg.start;
    }
    if (probe.compareBoundaryPoints(Range.START_TO_END, segRange) <= 0) {
      return seg.end;
    }
  }
  return index.text.length;
}

/**
 * Extract resilient W3C TextQuoteSelector + TextPositionSelector from a live DOM Range
 * without mutating any DOM node.
 */
export function extractTextQuoteSelector(
  range: Range,
  root: Node,
  pageUrl: string,
): TextQuoteWebSelector | null {
  if (range.collapsed) return null;
  const index = buildDocumentTextIndex(root);
  if (!index.text) return null;

  const startPos = boundaryToFlatOffset(index, range.startContainer, range.startOffset);
  const endPos = boundaryToFlatOffset(index, range.endContainer, range.endOffset);
  if (startPos === null || endPos === null || endPos <= startPos) {
    return null;
  }

  const exact = index.text.slice(startPos, endPos);
  if (!exact.trim()) return null;

  const prefixStart = Math.max(0, startPos - MAX_CONTEXT_CHARS);
  const suffixEnd = Math.min(index.text.length, endPos + MAX_CONTEXT_CHARS);

  return {
    type: 'TextQuoteSelector',
    exact,
    prefix: index.text.slice(prefixStart, startPos),
    suffix: index.text.slice(endPos, suffixEnd),
    start_pos: startPos,
    end_pos: endPos,
    page_url: pageUrl,
  };
}

function collapseWhitespaceWithMap(raw: string): { normalized: string; origIndices: number[] } {
  let normalized = '';
  const origIndices: number[] = [];
  let inSpace = false;

  for (let i = 0; i < raw.length; i += 1) {
    const ch = raw.charAt(i);
    if (/\s/.test(ch)) {
      if (!inSpace && normalized.length > 0) {
        normalized += ' ';
        origIndices.push(i);
        inSpace = true;
      }
    } else {
      normalized += ch;
      origIndices.push(i);
      inSpace = false;
    }
  }

  if (normalized.endsWith(' ')) {
    normalized = normalized.slice(0, -1);
    origIndices.pop();
  }

  return { normalized, origIndices };
}

function scoreContextMatch(
  fullText: string,
  matchStart: number,
  matchEnd: number,
  prefix: string,
  suffix: string,
  hintStart?: number,
): number {
  let score = 0;

  if (prefix) {
    const actualPrefix = fullText.slice(Math.max(0, matchStart - prefix.length), matchStart);
    let matchedFromEnd = 0;
    for (let i = 1; i <= Math.min(actualPrefix.length, prefix.length); i += 1) {
      if (actualPrefix[actualPrefix.length - i] === prefix[prefix.length - i]) {
        matchedFromEnd += 1;
      } else {
        break;
      }
    }
    score += (matchedFromEnd / prefix.length) * 50;
  }

  if (suffix) {
    const actualSuffix = fullText.slice(matchEnd, matchEnd + suffix.length);
    let matchedFromStart = 0;
    for (let i = 0; i < Math.min(actualSuffix.length, suffix.length); i += 1) {
      if (actualSuffix[i] === suffix[i]) {
        matchedFromStart += 1;
      } else {
        break;
      }
    }
    score += (matchedFromStart / suffix.length) * 50;
  }

  if (typeof hintStart === 'number' && hintStart >= 0) {
    const dist = Math.abs(matchStart - hintStart);
    score += Math.max(0, 10 - dist / 200);
  }

  return score;
}

function levenshteinBounded(a: string, b: string, maxDist: number): number {
  const m = a.length;
  const n = b.length;
  if (Math.abs(m - n) > maxDist) return maxDist + 1;

  let prev = new Int32Array(n + 1);
  let curr = new Int32Array(n + 1);
  for (let j = 0; j <= n; j += 1) prev[j] = j;

  for (let i = 1; i <= m; i += 1) {
    curr[0] = i;
    let rowMin = curr[0];
    const ca = a.charCodeAt(i - 1);
    for (let j = 1; j <= n; j += 1) {
      const cost = ca === b.charCodeAt(j - 1) ? 0 : 1;
      const val = Math.min((prev[j] ?? 0) + 1, (curr[j - 1] ?? 0) + 1, (prev[j - 1] ?? 0) + cost);
      curr[j] = val;
      if (val < rowMin) rowMin = val;
    }
    if (rowMin > maxDist) return maxDist + 1;
    const tmp = prev;
    prev = curr;
    curr = tmp;
  }
  return prev[n] ?? maxDist + 1;
}

export interface TextQuoteAnchorInput {
  exact: string;
  prefix?: string;
  suffix?: string;
  start_pos?: number;
  end_pos?: number;
}

function createRangeFromFlatOffsets(
  doc: Document,
  index: DocumentTextIndex,
  start: number,
  end: number,
): Range | null {
  const startBoundary = resolveOffsetToNode(index, start, false);
  const endBoundary = resolveOffsetToNode(index, end, true);
  if (!startBoundary || !endBoundary) return null;

  const range = doc.createRange();
  try {
    range.setStart(startBoundary.node, startBoundary.offset);
    range.setEnd(endBoundary.node, endBoundary.offset);
    return range.collapsed ? null : range;
  } catch {
    return null;
  }
}

/**
 * Re-anchor a W3C TextQuoteSelector + optional TextPositionSelector back onto a live DOM Range.
 * Adapted from MIT raindropio/highlight + BSD hypothesis/client anchoring cascade:
 * 1. Fast exact position verify (`start_pos`, `end_pos`)
 * 2. Exact quote search disambiguated by `prefix` + `suffix` context
 * 3. Whitespace-collapsed normalized match disambiguated by `prefix` + `suffix`
 * 4. Bounded fuzzy match (>= 85% similarity) for slight editorial edits
 */
export function findTextQuoteRange(
  root: Node,
  selector: TextQuoteAnchorInput,
): Range | null {
  const exact = selector.exact ?? '';
  if (!exact.trim()) return null;

  const doc = root.ownerDocument ?? (root as Document);
  const index = buildDocumentTextIndex(root);
  if (!index.text) return null;

  const prefix = selector.prefix ?? '';
  const suffix = selector.suffix ?? '';

  // 1. Fast path: exact TextPositionSelector verification
  if (
    typeof selector.start_pos === 'number' &&
    typeof selector.end_pos === 'number' &&
    selector.start_pos >= 0 &&
    selector.end_pos <= index.text.length &&
    index.text.slice(selector.start_pos, selector.end_pos) === exact
  ) {
    return createRangeFromFlatOffsets(doc, index, selector.start_pos, selector.end_pos);
  }

  // 2. All exact occurrences disambiguated by prefix/suffix
  const exactMatches: number[] = [];
  let searchFrom = 0;
  while (searchFrom <= index.text.length - exact.length) {
    const found = index.text.indexOf(exact, searchFrom);
    if (found === -1) break;
    exactMatches.push(found);
    searchFrom = found + 1;
  }

  if (exactMatches.length === 1) {
    const pos = exactMatches[0]!;
    return createRangeFromFlatOffsets(doc, index, pos, pos + exact.length);
  }

  if (exactMatches.length > 1) {
    let bestPos = exactMatches[0]!;
    let bestScore = -1;
    for (const pos of exactMatches) {
      const score = scoreContextMatch(
        index.text,
        pos,
        pos + exact.length,
        prefix,
        suffix,
        selector.start_pos,
      );
      if (score > bestScore) {
        bestScore = score;
        bestPos = pos;
      }
    }
    return createRangeFromFlatOffsets(doc, index, bestPos, bestPos + exact.length);
  }

  // 3. Whitespace-collapsed normalized match
  const normDoc = collapseWhitespaceWithMap(index.text);
  const normExact = collapseWhitespaceWithMap(exact).normalized;
  const normPrefix = collapseWhitespaceWithMap(prefix).normalized;
  const normSuffix = collapseWhitespaceWithMap(suffix).normalized;

  if (normExact.length > 0) {
    const normMatches: number[] = [];
    let from = 0;
    while (from <= normDoc.normalized.length - normExact.length) {
      const found = normDoc.normalized.indexOf(normExact, from);
      if (found === -1) break;
      normMatches.push(found);
      from = found + 1;
    }

    if (normMatches.length > 0) {
      let bestNormStart = normMatches[0]!;
      let bestScore = -1;
      for (const pos of normMatches) {
        const score = scoreContextMatch(
          normDoc.normalized,
          pos,
          pos + normExact.length,
          normPrefix,
          normSuffix,
        );
        if (score > bestScore) {
          bestScore = score;
          bestNormStart = pos;
        }
      }
      const origStart = normDoc.origIndices[bestNormStart];
      const origEndIndex = normDoc.origIndices[bestNormStart + normExact.length - 1];
      if (origStart !== undefined && origEndIndex !== undefined) {
        return createRangeFromFlatOffsets(doc, index, origStart, origEndIndex + 1);
      }
    }
  }

  // 4. Bounded fuzzy match (only for meaningful quotes >= 12 chars, >= 85% similarity)
  if (normExact.length >= 12 && normExact.length <= 600) {
    const lowerDoc = normDoc.normalized.toLowerCase();
    const lowerQuote = normExact.toLowerCase();
    const maxDist = Math.max(1, Math.floor(lowerQuote.length * 0.15));

    // Anchor candidate positions using 6-char seeds from start, middle, and end of quote
    const seedLen = Math.min(6, Math.max(4, Math.floor(lowerQuote.length / 4)));
    const seedOffsets = [
      0,
      Math.floor(lowerQuote.length / 3),
      Math.floor((lowerQuote.length * 2) / 3),
      Math.max(0, lowerQuote.length - seedLen),
    ];

    const candidateStarts = new Set<number>();
    for (const seedOffset of seedOffsets) {
      const seed = lowerQuote.slice(seedOffset, seedOffset + seedLen);
      let idx = lowerDoc.indexOf(seed);
      let hits = 0;
      while (idx !== -1 && hits < 40) {
        const estStart = Math.max(0, idx - seedOffset);
        candidateStarts.add(estStart);
        idx = lowerDoc.indexOf(seed, idx + 1);
        hits += 1;
      }
    }

    let bestStart = -1;
    let bestEnd = -1;
    let bestCombined = -Infinity;

    for (const start of candidateStarts) {
      const minLen = Math.max(1, lowerQuote.length - maxDist);
      const maxLen = Math.min(lowerDoc.length - start, lowerQuote.length + maxDist);
      for (let len = minLen; len <= maxLen; len += 1) {
        const slice = lowerDoc.slice(start, start + len);
        const dist = levenshteinBounded(lowerQuote, slice, maxDist);
        if (dist <= maxDist) {
          const similarity = 1 - dist / Math.max(lowerQuote.length, len);
          if (similarity >= 0.85) {
            const ctxScore = scoreContextMatch(
              normDoc.normalized,
              start,
              start + len,
              normPrefix,
              normSuffix,
            );
            const combined = similarity * 100 + ctxScore * 0.25;
            if (combined > bestCombined) {
              bestCombined = combined;
              bestStart = start;
              bestEnd = start + len;
            }
          }
        }
      }
    }

    if (bestStart >= 0 && bestEnd > bestStart) {
      const origStart = normDoc.origIndices[bestStart];
      const origEndIndex = normDoc.origIndices[bestEnd - 1];
      if (origStart !== undefined && origEndIndex !== undefined) {
        return createRangeFromFlatOffsets(doc, index, origStart, origEndIndex + 1);
      }
    }
  }

  return null;
}
