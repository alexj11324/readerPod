/**
 * Mark matched inline code within one Markdown range. Count delimiters first
 * so an unmatched backtick cannot hide all later prose. Existing block code
 * and its delimiters are excluded from both passes.
 */
export function markInlineCode(
  text: string,
  mask: Uint8Array,
  from = 0,
  to = text.length,
): void {
  const remainingBacktickRuns = new Map<number, number>();
  for (let index = from; index < to; index += 1) {
    if (mask[index] || text[index] !== "`") continue;
    let end = index + 1;
    while (end < to && text[end] === "`") end += 1;
    const length = end - index;
    remainingBacktickRuns.set(length, (remainingBacktickRuns.get(length) || 0) + 1);
    index = end - 1;
  }

  let activeInlineLength: number | null = null;
  for (let index = from; index < to; index += 1) {
    if (mask[index]) continue;
    if (text[index] !== "`") {
      if (activeInlineLength !== null) mask[index] = 1;
      continue;
    }

    let end = index + 1;
    while (end < to && text[end] === "`") end += 1;
    const length = end - index;
    const remaining = (remainingBacktickRuns.get(length) || 0) - 1;
    remainingBacktickRuns.set(length, remaining);

    if (activeInlineLength === null) {
      if (remaining > 0) {
        activeInlineLength = length;
        mask.fill(1, index, end);
      }
    } else {
      mask.fill(1, index, end);
      if (length === activeInlineLength) activeInlineLength = null;
    }
    index = end - 1;
  }
}
