import { extractTextQuoteSelector, findTextQuoteRange } from './text-quote';
import type { ExtensionHighlight, HighlightColor, TextQuoteWebSelector } from './types';

export const HIGHLIGHT_COLORS: readonly HighlightColor[] = ['yellow', 'blue', 'green', 'pink'];
export const EXTENSION_UI_HOST_ID = 'readerpod-ext-ui-root';

export const HIGHLIGHT_PALETTE: Record<
  HighlightColor,
  {
    label: string;
    fill: string;
    underline: string;
    swatchBg: string;
    swatchBorder: string;
    quoteBg: string;
    quoteBorder: string;
  }
> = {
  yellow: {
    label: 'Yellow',
    fill: 'rgba(254, 240, 138, 0.72)',
    underline: '#D97706',
    swatchBg: '#FDE047',
    swatchBorder: '#CA8A04',
    quoteBg: '#FEFCE8',
    quoteBorder: '#EAB308',
  },
  blue: {
    label: 'Blue',
    fill: 'rgba(147, 197, 253, 0.50)',
    underline: '#2563EB',
    swatchBg: '#93C5FD',
    swatchBorder: '#2563EB',
    quoteBg: '#EFF6FF',
    quoteBorder: '#3B82F6',
  },
  green: {
    label: 'Green',
    fill: 'rgba(134, 239, 172, 0.50)',
    underline: '#059669',
    swatchBg: '#86EFAC',
    swatchBorder: '#059669',
    quoteBg: '#ECFDF5',
    quoteBorder: '#10B981',
  },
  pink: {
    label: 'Pink',
    fill: 'rgba(249, 168, 212, 0.52)',
    underline: '#DB2777',
    swatchBg: '#F9A8D4',
    swatchBorder: '#DB2777',
    quoteBg: '#FDF2F8',
    quoteBorder: '#EC4899',
  },
};

export function normalizeHighlightColor(raw: string | undefined | null): HighlightColor {
  if (raw === 'blue' || raw === 'green' || raw === 'pink' || raw === 'yellow') {
    return raw;
  }
  return 'yellow';
}

export function getHighlightRegistryKey(color: HighlightColor, hasNote: boolean): string {
  return hasNote ? `readerpod-highlight-${color}-noted` : `readerpod-highlight-${color}`;
}

// ADR-0047 visual rules:
// - Plain highlight: background fill ONLY, strictly ZERO underline
// - Noted highlight: background fill + color-matched DOTTED underline (text-decoration-style: dotted)
const HIGHLIGHT_DOCUMENT_CSS = HIGHLIGHT_COLORS.map((color) => {
  const token = HIGHLIGHT_PALETTE[color];
  const plainKey = getHighlightRegistryKey(color, false);
  const notedKey = getHighlightRegistryKey(color, true);
  return `
::highlight(${plainKey}) {
  background-color: ${token.fill};
  color: inherit;
}
::highlight(${notedKey}) {
  background-color: ${token.fill};
  color: inherit;
  text-decoration-line: underline;
  text-decoration-style: dotted;
  text-decoration-color: ${token.underline};
  text-decoration-thickness: 2px;
}`;
}).join('\n');

// Pure scoped CSS with px units ONLY (ZERO Tailwind, ZERO @property, ZERO rem!)
const SHADOW_UI_CSS = `
:host {
  all: initial;
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
  color: #18181b;
  font-size: 13px;
  line-height: 1.45;
  box-sizing: border-box;
}

*, *::before, *::after {
  box-sizing: border-box;
}

.rp-layer {
  margin: 0;
  padding: 0;
  border: 0;
  background: transparent;
  overflow: visible;
  color: inherit;
}

.rp-toast {
  position: fixed;
  top: 16px;
  right: 16px;
  z-index: 2147483647;
  display: flex;
  align-items: center;
  gap: 8px;
  max-width: 340px;
  padding: 10px 14px;
  border-radius: 12px;
  background: #111111;
  color: #FFFFFF;
  border: 1px solid rgba(255, 255, 255, 0.14);
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.28);
  font-size: 13px;
  font-weight: 500;
  line-height: 18px;
}

.rp-toast-dot {
  width: 8px;
  height: 8px;
  border-radius: 999px;
  background: #60C38A;
  flex-shrink: 0;
}

.rp-toast-dot.error {
  background: #F49790;
}

.rp-toast-dot.info {
  background: #D4D4D4;
}

.rp-popover {
  position: fixed;
  z-index: 2147483647;
  width: 312px;
  border-radius: 16px;
  background: #FFFFFF;
  color: #111111;
  border: 1px solid rgba(0, 0, 0, 0.10);
  box-shadow: 0 16px 40px rgba(0, 0, 0, 0.14), 0 2px 6px rgba(0, 0, 0, 0.06);
  padding: 12px;
  font-size: 13px;
}

.rp-popover-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-bottom: 10px;
}

.rp-popover-badge {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 11px;
  font-weight: 600;
  letter-spacing: 0.02em;
  color: #666666;
}

.rp-popover-swatch {
  width: 10px;
  height: 10px;
  border-radius: 999px;
  border: 1px solid #B8860B;
}

.rp-color-row {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.rp-color-dot {
  appearance: none;
  width: 18px;
  height: 18px;
  border-radius: 999px;
  padding: 0;
  cursor: pointer;
  border: 1.5px solid transparent;
  transition: transform 120ms ease;
}

.rp-color-dot:hover {
  transform: scale(1.12);
}

.rp-color-dot[aria-pressed="true"] {
  box-shadow: 0 0 0 2px #FFFFFF, 0 0 0 3.5px #111111;
}

.rp-popover-close {
  appearance: none;
  border: none;
  background: transparent;
  color: #737373;
  cursor: pointer;
  width: 24px;
  height: 24px;
  border-radius: 999px;
  font-size: 16px;
  line-height: 24px;
  text-align: center;
  padding: 0;
}

.rp-popover-close:hover {
  background: rgba(0, 0, 0, 0.06);
  color: #111111;
}

.rp-popover-quote {
  margin: 0 0 10px 0;
  padding: 2px 0 2px 10px;
  border-left: 2px solid #111111;
  background: transparent;
  font-family: Georgia, "Songti SC", serif;
  font-size: 12.5px;
  line-height: 18px;
  color: #525252;
  max-height: 68px;
  overflow: hidden;
  display: -webkit-box;
  -webkit-line-clamp: 3;
  -webkit-box-orient: vertical;
}

.rp-note-input {
  width: 100%;
  min-height: 68px;
  resize: vertical;
  padding: 8px 10px;
  border-radius: 10px;
  border: 1px solid rgba(0, 0, 0, 0.12);
  background: #FFFFFF;
  color: #111111;
  font-family: inherit;
  font-size: 13px;
  line-height: 18px;
  outline: none;
}

.rp-note-input:focus {
  border-color: #111111;
  box-shadow: 0 0 0 2px rgba(0, 0, 0, 0.10);
}

.rp-popover-actions {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-top: 10px;
}

.rp-btn-group {
  display: flex;
  align-items: center;
  gap: 6px;
}

.rp-btn {
  appearance: none;
  border: 1px solid rgba(0, 0, 0, 0.12);
  background: #FFFFFF;
  color: #525252;
  border-radius: 999px;
  padding: 6px 11px;
  font-size: 12px;
  font-weight: 500;
  line-height: 16px;
  cursor: pointer;
}

.rp-btn:hover {
  background: #F5F5F5;
  color: #111111;
}

.rp-btn-primary {
  background: #111111;
  color: #FFFFFF;
  border-color: #111111;
  font-weight: 600;
}

.rp-btn-primary:hover {
  background: #262626;
  color: #FFFFFF;
}

.rp-btn-danger {
  color: #B91C1C;
  border-color: rgba(220, 38, 38, 0.24);
}

.rp-btn-danger:hover {
  background: rgba(220, 38, 38, 0.08);
  color: #B91C1C;
}

.rp-sel-bar {
  position: fixed;
  z-index: 2147483647;
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 5px 8px;
  border-radius: 999px;
  background: #111111;
  color: #FFFFFF;
  border: 1px solid rgba(255, 255, 255, 0.14);
  box-shadow: 0 12px 30px rgba(0, 0, 0, 0.28);
}

.rp-sel-divider {
  width: 1px;
  height: 16px;
  background: rgba(255, 255, 255, 0.16);
}

.rp-sel-btn {
  appearance: none;
  border: none;
  background: transparent;
  color: #FFFFFF;
  padding: 5px 9px;
  border-radius: 999px;
  font-size: 12px;
  font-weight: 500;
  line-height: 16px;
  cursor: pointer;
  white-space: nowrap;
}

.rp-sel-btn:hover {
  background: rgba(255, 255, 255, 0.14);
}

@media (prefers-color-scheme: dark) {
  .rp-popover {
    background: #141414;
    color: #FAFAFA;
    border-color: rgba(255, 255, 255, 0.12);
  }
  .rp-popover-badge {
    color: #8A8A8A;
  }
  .rp-color-dot[aria-pressed="true"] {
    box-shadow: 0 0 0 2px #141414, 0 0 0 3.5px #FFFFFF;
  }
  .rp-popover-close {
    color: #8A8A8A;
  }
  .rp-popover-close:hover {
    background: rgba(255, 255, 255, 0.08);
    color: #FAFAFA;
  }
  .rp-popover-quote {
    background: transparent !important;
    border-left-color: #FAFAFA;
    color: #B5B5B5;
  }
  .rp-note-input {
    background: #0A0A0A;
    border-color: rgba(255, 255, 255, 0.14);
    color: #FAFAFA;
  }
  .rp-note-input:focus {
    background: #0A0A0A;
    border-color: #FFFFFF;
    box-shadow: 0 0 0 2px rgba(255, 255, 255, 0.16);
  }
  .rp-btn {
    background: #1E1E1E;
    color: #FAFAFA;
    border-color: rgba(255, 255, 255, 0.14);
  }
  .rp-btn:hover {
    background: #2A2A2A;
    color: #FAFAFA;
  }
  .rp-btn-primary {
    background: #FFFFFF;
    color: #0A0A0A;
    border-color: #FFFFFF;
  }
  .rp-btn-primary:hover {
    background: #E5E5E5;
  }
  .rp-btn-danger {
    color: #FCA5A5;
    border-color: rgba(248, 113, 113, 0.28);
  }
  .rp-btn-danger:hover {
    background: rgba(248, 113, 113, 0.15);
    color: #FCA5A5;
  }
}
`;

export interface HighlightCallbacks {
  onCreateHighlight: (
    selector: TextQuoteWebSelector,
    options: { openNote: boolean; color: HighlightColor },
  ) => Promise<ExtensionHighlight | null>;
  onUpdateHighlight: (
    highlightId: string,
    patch: { note_body?: string; color?: HighlightColor },
  ) => Promise<ExtensionHighlight | null>;
  onDeleteHighlight: (highlightId: string) => Promise<boolean>;
}

interface ActiveHighlightEntry {
  highlight: ExtensionHighlight;
  range: Range;
}

function showPopoverSafe(el: HTMLElement): void {
  try {
    if (typeof (el as HTMLElement & { showPopover?: () => void }).showPopover === 'function') {
      (el as HTMLElement & { showPopover: () => void }).showPopover();
    }
  } catch {
    // Fallback to fixed positioning when Popover API unavailable
  }
}

function hidePopoverSafe(el: HTMLElement): void {
  try {
    if (typeof (el as HTMLElement & { hidePopover?: () => void }).hidePopover === 'function') {
      (el as HTMLElement & { hidePopover: () => void }).hidePopover();
    }
  } catch {
    // Ignore
  }
}

function getHighlightCtor(): (new (...ranges: AbstractRange[]) => Highlight) | null {
  const ctor = (globalThis as unknown as { Highlight?: new (...ranges: AbstractRange[]) => Highlight }).Highlight;
  return typeof ctor === 'function' ? ctor : null;
}

function getCssHighlightsRegistry(): Map<string, Highlight> | null {
  const cssObj = (globalThis as unknown as { CSS?: { highlights?: Map<string, Highlight> } }).CSS;
  return cssObj?.highlights ?? null;
}

export class OpenWebHighlightEngine {
  private readonly doc: Document;
  private readonly win: Window;
  private readonly callbacks: HighlightCallbacks;
  private readonly entries = new Map<string, ActiveHighlightEntry>();

  private shadowHost: HTMLElement | null = null;
  private shadowRoot: ShadowRoot | null = null;
  private toastEl: HTMLElement | null = null;
  private toastTimer: ReturnType<typeof setTimeout> | null = null;
  private popoverEl: HTMLElement | null = null;
  private activePopoverHighlightId: string | null = null;
  private selectionBarEl: HTMLElement | null = null;
  private highlighterMode = false;
  private cssInjected = false;
  private listenersBound = false;

  constructor(doc: Document, callbacks: HighlightCallbacks) {
    this.doc = doc;
    this.win = doc.defaultView ?? globalThis.window;
    this.callbacks = callbacks;
  }

  init(): void {
    this.injectHighlightStyles();
    this.ensureShadowHost();
    if (!this.listenersBound) {
      this.doc.addEventListener('click', this.handleDocumentClick, true);
      this.doc.addEventListener('mouseup', this.handleDocumentMouseUp, true);
      this.doc.addEventListener('keydown', this.handleKeyDown, true);
      this.listenersBound = true;
    }
  }

  destroy(): void {
    if (this.listenersBound) {
      this.doc.removeEventListener('click', this.handleDocumentClick, true);
      this.doc.removeEventListener('mouseup', this.handleDocumentMouseUp, true);
      this.doc.removeEventListener('keydown', this.handleKeyDown, true);
      this.listenersBound = false;
    }
    this.closeNotePopover();
    this.closeSelectionBar();
    this.entries.clear();
    this.syncCssHighlights();
    this.shadowHost?.remove();
    this.shadowHost = null;
    this.shadowRoot = null;
  }

  setHighlighterMode(enabled: boolean): void {
    this.highlighterMode = enabled;
    if (!enabled) {
      this.closeSelectionBar();
    }
  }

  isHighlighterMode(): boolean {
    return this.highlighterMode;
  }

  getActiveCount(): number {
    return this.entries.size;
  }

  getActiveHighlight(id: string): ExtensionHighlight | null {
    return this.entries.get(id)?.highlight ?? null;
  }

  /**
   * Inject `::highlight(...)` stylesheet via constructable CSSStyleSheet (CSP-safe).
   */
  injectHighlightStyles(): void {
    if (this.cssInjected) return;
    try {
      const SheetCtor =
        (this.win as unknown as { CSSStyleSheet?: typeof CSSStyleSheet }).CSSStyleSheet ??
        globalThis.CSSStyleSheet;
      if (SheetCtor && Array.isArray(this.doc.adoptedStyleSheets)) {
        const sheet = new SheetCtor();
        sheet.replaceSync(HIGHLIGHT_DOCUMENT_CSS);
        this.doc.adoptedStyleSheets = [...this.doc.adoptedStyleSheets, sheet];
        this.cssInjected = true;
      }
    } catch {
      // Fallback handled by chrome.scripting.insertCSS from background if needed
    }
  }

  private ensureShadowHost(): ShadowRoot {
    if (this.shadowRoot && this.shadowHost?.isConnected) {
      return this.shadowRoot;
    }

    const existing = this.doc.getElementById(EXTENSION_UI_HOST_ID);
    if (existing) {
      existing.remove();
    }

    const host = this.doc.createElement('div');
    host.id = EXTENSION_UI_HOST_ID;
    host.setAttribute('data-readerpod-extension-ui', 'true');
    const root = host.attachShadow({ mode: 'open' });

    try {
      const SheetCtor =
        (this.win as unknown as { CSSStyleSheet?: typeof CSSStyleSheet }).CSSStyleSheet ??
        globalThis.CSSStyleSheet;
      if (SheetCtor && Array.isArray(root.adoptedStyleSheets)) {
        const sheet = new SheetCtor();
        sheet.replaceSync(SHADOW_UI_CSS);
        root.adoptedStyleSheets = [sheet];
      } else {
        const styleEl = this.doc.createElement('style');
        styleEl.textContent = SHADOW_UI_CSS;
        root.appendChild(styleEl);
      }
    } catch {
      const styleEl = this.doc.createElement('style');
      styleEl.textContent = SHADOW_UI_CSS;
      root.appendChild(styleEl);
    }

    (this.doc.body ?? this.doc.documentElement).appendChild(host);
    this.shadowHost = host;
    this.shadowRoot = root;
    return root;
  }

  /**
   * Synchronize all active Ranges into native 4-color `CSS.highlights` with ZERO DOM mutation.
   * Plain highlights render fill-only; noted highlights render fill + color-matched dotted underline.
   */
  syncCssHighlights(): void {
    const registry = getCssHighlightsRegistry();
    const HighlightCtor = getHighlightCtor();
    if (!registry || !HighlightCtor) return;

    const buckets = new Map<string, Range[]>();
    for (const color of HIGHLIGHT_COLORS) {
      buckets.set(getHighlightRegistryKey(color, false), []);
      buckets.set(getHighlightRegistryKey(color, true), []);
    }

    for (const entry of this.entries.values()) {
      const color = normalizeHighlightColor(entry.highlight.color);
      const hasNote = Boolean(entry.highlight.note_body && entry.highlight.note_body.trim().length > 0);
      const key = getHighlightRegistryKey(color, hasNote);
      buckets.get(key)?.push(entry.range);
    }

    for (const [key, ranges] of buckets.entries()) {
      if (ranges.length > 0) {
        registry.set(key, new HighlightCtor(...ranges));
      } else {
        registry.delete(key);
      }
    }
  }

  /**
   * Re-anchor and paint a list of persisted highlights fetched from the backend.
   */
  restoreHighlights(highlights: ExtensionHighlight[]): { restored: number; unresolved: number } {
    this.init();
    this.entries.clear();
    let restored = 0;
    let unresolved = 0;

    const rootNode = this.doc.body ?? this.doc.documentElement;
    if (!rootNode) {
      return { restored: 0, unresolved: highlights.length };
    }

    for (const hl of highlights) {
      const ws = hl.web_selector as Partial<TextQuoteWebSelector> | null | undefined;
      const exact = (typeof ws?.exact === 'string' && ws.exact) || hl.quoted_text;
      const prefix = (typeof ws?.prefix === 'string' && ws.prefix) || hl.prefix_context || '';
      const suffix = (typeof ws?.suffix === 'string' && ws.suffix) || hl.suffix_context || '';
      const startPos = typeof ws?.start_pos === 'number' ? ws.start_pos : undefined;
      const endPos = typeof ws?.end_pos === 'number' ? ws.end_pos : undefined;

      const range = findTextQuoteRange(rootNode, {
        exact,
        prefix,
        suffix,
        start_pos: startPos,
        end_pos: endPos,
      });

      if (range) {
        this.entries.set(hl.id, { highlight: hl, range });
        restored += 1;
      } else {
        unresolved += 1;
      }
    }

    this.syncCssHighlights();
    return { restored, unresolved };
  }

  /**
   * Capture current user text selection as a W3C TextQuoteSelector & persist it.
   */
  async highlightCurrentSelection(options?: {
    openNote?: boolean;
    color?: HighlightColor;
  }): Promise<ExtensionHighlight | null> {
    this.init();
    const sel = this.win.getSelection?.();
    if (!sel || sel.rangeCount === 0 || sel.isCollapsed) {
      this.showToast('Select text on the page to highlight.', 'info');
      return null;
    }

    const range = sel.getRangeAt(0).cloneRange();
    const rootNode = this.doc.body ?? this.doc.documentElement;
    if (!rootNode) return null;

    const selector = extractTextQuoteSelector(range, rootNode, this.win.location?.href ?? '');
    if (!selector) {
      this.showToast('Could not anchor the selected text.', 'error');
      return null;
    }

    sel.removeAllRanges();
    this.closeSelectionBar();

    const color = options?.color ?? 'yellow';
    const created = await this.callbacks.onCreateHighlight(selector, {
      openNote: Boolean(options?.openNote),
      color,
    });
    if (!created) return null;

    this.entries.set(created.id, { highlight: created, range });
    this.syncCssHighlights();

    if (options?.openNote) {
      this.openNotePopover(created.id, this.getPrimaryRectForRange(range), true);
    } else {
      this.showToast('Highlighted to ReaderPod', 'success');
    }

    return created;
  }

  addOrUpdateRenderedHighlight(highlight: ExtensionHighlight, range?: Range): void {
    this.init();
    const existing = this.entries.get(highlight.id);
    const resolvedRange =
      range ??
      existing?.range ??
      findTextQuoteRange(this.doc.body ?? this.doc.documentElement, {
        exact: highlight.quoted_text,
        prefix: highlight.prefix_context,
        suffix: highlight.suffix_context,
      });

    if (resolvedRange) {
      this.entries.set(highlight.id, { highlight, range: resolvedRange });
      this.syncCssHighlights();
    }
  }

  removeRenderedHighlight(highlightId: string): void {
    this.entries.delete(highlightId);
    if (this.activePopoverHighlightId === highlightId) {
      this.closeNotePopover();
    }
    this.syncCssHighlights();
  }

  /**
   * Show a tiny, non-intrusive Shadow DOM confirmation toast using Top Layer popover="manual".
   */
  showToast(message: string, variant: 'success' | 'info' | 'error' = 'success'): void {
    const root = this.ensureShadowHost();
    if (this.toastEl) {
      hidePopoverSafe(this.toastEl);
      this.toastEl.remove();
      this.toastEl = null;
    }
    if (this.toastTimer) {
      clearTimeout(this.toastTimer);
      this.toastTimer = null;
    }

    const layer = this.doc.createElement('div');
    layer.className = 'rp-layer';
    layer.setAttribute('popover', 'manual');
    layer.setAttribute('role', 'status');
    layer.setAttribute('aria-live', 'polite');

    const toast = this.doc.createElement('div');
    toast.className = 'rp-toast';
    toast.setAttribute('data-testid', 'readerpod-toast');

    const dot = this.doc.createElement('span');
    dot.className = `rp-toast-dot ${variant}`;
    const label = this.doc.createElement('span');
    label.textContent = message;

    toast.appendChild(dot);
    toast.appendChild(label);
    layer.appendChild(toast);
    root.appendChild(layer);
    showPopoverSafe(layer);
    this.toastEl = layer;

    this.toastTimer = setTimeout(() => {
      if (this.toastEl === layer) {
        hidePopoverSafe(layer);
        layer.remove();
        this.toastEl = null;
      }
    }, 3200);
  }

  /**
   * Hit-test all active highlight Ranges at viewport coordinates (clientX, clientY).
   */
  hitTestHighlightAtPoint(clientX: number, clientY: number): { id: string; rect: DOMRect } | null {
    const tolerance = 3;
    for (const [id, entry] of this.entries.entries()) {
      const rects = Array.from(entry.range.getClientRects?.() ?? []);
      for (const rect of rects) {
        if (rect.width === 0 && rect.height === 0) continue;
        if (
          clientX >= rect.left - tolerance &&
          clientX <= rect.right + tolerance &&
          clientY >= rect.top - tolerance &&
          clientY <= rect.bottom + tolerance
        ) {
          return { id, rect };
        }
      }
    }
    return null;
  }

  private getPrimaryRectForRange(range: Range): DOMRect {
    const rects = Array.from(range.getClientRects?.() ?? []);
    const first = rects.find((r) => r.width > 0 && r.height > 0);
    if (first) return first;
    return range.getBoundingClientRect();
  }

  openNotePopover(highlightId: string, anchorRect: DOMRect, focusInput = false): void {
    const entry = this.entries.get(highlightId);
    if (!entry) return;

    this.closeNotePopover();
    this.closeSelectionBar();

    let selectedColor = normalizeHighlightColor(entry.highlight.color);
    const root = this.ensureShadowHost();
    const layer = this.doc.createElement('div');
    layer.className = 'rp-layer';
    layer.setAttribute('popover', 'manual');

    const popover = this.doc.createElement('div');
    popover.className = 'rp-popover';
    popover.setAttribute('data-testid', 'readerpod-highlight-popover');
    popover.setAttribute('data-highlight-id', highlightId);

    const vw = this.win.innerWidth || 1024;
    const vh = this.win.innerHeight || 768;
    const popWidth = 312;
    const popHeight = 250;
    const left = Math.max(12, Math.min(anchorRect.left, vw - popWidth - 12));
    const preferBelow = anchorRect.bottom + 10 + popHeight <= vh;
    const top = preferBelow
      ? Math.max(12, anchorRect.bottom + 10)
      : Math.max(12, anchorRect.top - popHeight - 10);

    popover.style.left = `${Math.round(left)}px`;
    popover.style.top = `${Math.round(top)}px`;

    // Header: badge + 4-color picker + close button
    const header = this.doc.createElement('div');
    header.className = 'rp-popover-header';

    const badge = this.doc.createElement('span');
    badge.className = 'rp-popover-badge';
    const swatch = this.doc.createElement('span');
    swatch.className = 'rp-popover-swatch';
    const badgeText = this.doc.createElement('span');
    badgeText.textContent = 'Highlight';
    badge.appendChild(swatch);
    badge.appendChild(badgeText);

    const colorRow = this.doc.createElement('div');
    colorRow.className = 'rp-color-row';
    colorRow.setAttribute('role', 'group');
    colorRow.setAttribute('aria-label', 'Highlight color');

    const quoteEl = this.doc.createElement('blockquote');
    quoteEl.className = 'rp-popover-quote';
    quoteEl.textContent = entry.highlight.quoted_text;

    const colorButtons = new Map<HighlightColor, HTMLButtonElement>();
    const applyColorVisuals = (color: HighlightColor) => {
      const token = HIGHLIGHT_PALETTE[color];
      swatch.style.background = token.swatchBg;
      swatch.style.borderColor = token.swatchBorder;
      quoteEl.style.background = token.quoteBg;
      quoteEl.style.borderLeftColor = token.quoteBorder;
      for (const [c, btn] of colorButtons.entries()) {
        btn.setAttribute('aria-pressed', c === color ? 'true' : 'false');
      }
    };

    for (const color of HIGHLIGHT_COLORS) {
      const token = HIGHLIGHT_PALETTE[color];
      const dotBtn = this.doc.createElement('button');
      dotBtn.type = 'button';
      dotBtn.className = 'rp-color-dot';
      dotBtn.style.background = token.swatchBg;
      dotBtn.style.borderColor = token.swatchBorder;
      dotBtn.setAttribute('aria-label', `Highlight color ${token.label}`);
      dotBtn.setAttribute('data-testid', `readerpod-color-btn-${color}`);
      dotBtn.addEventListener('click', async () => {
        if (color === selectedColor) return;
        selectedColor = color;
        applyColorVisuals(color);
        const updated = await this.callbacks.onUpdateHighlight(highlightId, { color });
        if (updated) {
          const current = this.entries.get(highlightId);
          if (current) {
            this.entries.set(highlightId, { ...current, highlight: updated });
            this.syncCssHighlights();
          }
          this.showToast(`Changed to ${token.label}`, 'info');
        }
      });
      colorButtons.set(color, dotBtn);
      colorRow.appendChild(dotBtn);
    }

    applyColorVisuals(selectedColor);

    const closeBtn = this.doc.createElement('button');
    closeBtn.type = 'button';
    closeBtn.className = 'rp-popover-close';
    closeBtn.setAttribute('aria-label', 'Close highlight popover');
    closeBtn.textContent = '×';
    closeBtn.addEventListener('click', () => this.closeNotePopover());

    header.appendChild(badge);
    header.appendChild(colorRow);
    header.appendChild(closeBtn);

    // Note textarea
    const textarea = this.doc.createElement('textarea');
    textarea.className = 'rp-note-input';
    textarea.placeholder = 'Add a note to this highlight…';
    textarea.value = entry.highlight.note_body ?? '';
    textarea.setAttribute('data-testid', 'readerpod-highlight-note-input');

    // Actions row
    const actions = this.doc.createElement('div');
    actions.className = 'rp-popover-actions';

    const deleteBtn = this.doc.createElement('button');
    deleteBtn.type = 'button';
    deleteBtn.className = 'rp-btn rp-btn-danger';
    deleteBtn.setAttribute('data-testid', 'readerpod-highlight-delete-btn');
    deleteBtn.textContent = 'Delete';
    deleteBtn.addEventListener('click', async () => {
      deleteBtn.disabled = true;
      const ok = await this.callbacks.onDeleteHighlight(highlightId);
      if (ok) {
        this.removeRenderedHighlight(highlightId);
        this.showToast('Highlight removed', 'info');
      } else {
        deleteBtn.disabled = false;
      }
    });

    const rightGroup = this.doc.createElement('div');
    rightGroup.className = 'rp-btn-group';

    const copyBtn = this.doc.createElement('button');
    copyBtn.type = 'button';
    copyBtn.className = 'rp-btn';
    copyBtn.textContent = 'Copy';
    copyBtn.addEventListener('click', async () => {
      try {
        await navigator.clipboard?.writeText(entry.highlight.quoted_text);
        this.showToast('Quote copied', 'info');
      } catch {
        // Ignore clipboard errors in restricted frames
      }
    });

    const saveBtn = this.doc.createElement('button');
    saveBtn.type = 'button';
    saveBtn.className = 'rp-btn rp-btn-primary';
    saveBtn.setAttribute('data-testid', 'readerpod-highlight-save-note-btn');
    saveBtn.textContent = 'Save Note';
    saveBtn.addEventListener('click', async () => {
      saveBtn.disabled = true;
      const updated = await this.callbacks.onUpdateHighlight(highlightId, {
        note_body: textarea.value,
        color: selectedColor,
      });
      if (updated) {
        const current = this.entries.get(highlightId);
        if (current) {
          this.entries.set(highlightId, { ...current, highlight: updated });
          this.syncCssHighlights();
        }
        this.closeNotePopover();
        this.showToast(textarea.value.trim() ? 'Note saved' : 'Note cleared', 'success');
      } else {
        saveBtn.disabled = false;
      }
    });

    rightGroup.appendChild(copyBtn);
    rightGroup.appendChild(saveBtn);
    actions.appendChild(deleteBtn);
    actions.appendChild(rightGroup);

    popover.appendChild(header);
    popover.appendChild(quoteEl);
    popover.appendChild(textarea);
    popover.appendChild(actions);
    layer.appendChild(popover);
    root.appendChild(layer);
    showPopoverSafe(layer);

    this.popoverEl = layer;
    this.activePopoverHighlightId = highlightId;

    if (focusInput) {
      textarea.focus();
    }
  }

  closeNotePopover(): void {
    if (this.popoverEl) {
      hidePopoverSafe(this.popoverEl);
      this.popoverEl.remove();
      this.popoverEl = null;
    }
    this.activePopoverHighlightId = null;
  }

  private openSelectionBar(anchorRect: DOMRect): void {
    this.closeSelectionBar();
    const root = this.ensureShadowHost();
    const layer = this.doc.createElement('div');
    layer.className = 'rp-layer';
    layer.setAttribute('popover', 'manual');

    const bar = this.doc.createElement('div');
    bar.className = 'rp-sel-bar';
    bar.setAttribute('data-testid', 'readerpod-selection-bar');

    const vw = this.win.innerWidth || 1024;
    const left = Math.max(12, Math.min(anchorRect.left + anchorRect.width / 2 - 110, vw - 230));
    const top = Math.max(12, anchorRect.top - 44);
    bar.style.left = `${Math.round(left)}px`;
    bar.style.top = `${Math.round(top)}px`;

    for (const color of HIGHLIGHT_COLORS) {
      const token = HIGHLIGHT_PALETTE[color];
      const dotBtn = this.doc.createElement('button');
      dotBtn.type = 'button';
      dotBtn.className = 'rp-color-dot';
      dotBtn.style.background = token.swatchBg;
      dotBtn.style.borderColor = token.swatchBorder;
      dotBtn.setAttribute('aria-label', `Highlight ${token.label}`);
      dotBtn.addEventListener('mousedown', (e) => e.preventDefault());
      dotBtn.addEventListener('click', () => {
        void this.highlightCurrentSelection({ openNote: false, color });
      });
      bar.appendChild(dotBtn);
    }

    const divider = this.doc.createElement('span');
    divider.className = 'rp-sel-divider';
    bar.appendChild(divider);

    const noteBtn = this.doc.createElement('button');
    noteBtn.type = 'button';
    noteBtn.className = 'rp-sel-btn';
    noteBtn.textContent = 'Add Note';
    noteBtn.addEventListener('mousedown', (e) => e.preventDefault());
    noteBtn.addEventListener('click', () => {
      void this.highlightCurrentSelection({ openNote: true, color: 'yellow' });
    });

    bar.appendChild(noteBtn);
    layer.appendChild(bar);
    root.appendChild(layer);
    showPopoverSafe(layer);
    this.selectionBarEl = layer;
  }

  private closeSelectionBar(): void {
    if (this.selectionBarEl) {
      hidePopoverSafe(this.selectionBarEl);
      this.selectionBarEl.remove();
      this.selectionBarEl = null;
    }
  }

  private isEventInsideOwnUi(event: Event): boolean {
    if (!this.shadowHost) return false;
    const path = typeof event.composedPath === 'function' ? event.composedPath() : [];
    return path.includes(this.shadowHost) || event.target === this.shadowHost;
  }

  private readonly handleDocumentClick = (event: MouseEvent): void => {
    if (this.isEventInsideOwnUi(event)) return;

    const sel = this.win.getSelection?.();
    if (sel && !sel.isCollapsed && sel.toString().trim().length > 0) {
      return;
    }

    const hit = this.hitTestHighlightAtPoint(event.clientX, event.clientY);
    if (hit) {
      this.openNotePopover(hit.id, hit.rect, false);
    } else if (this.popoverEl) {
      this.closeNotePopover();
    }
  };

  private readonly handleDocumentMouseUp = (event: MouseEvent): void => {
    if (this.isEventInsideOwnUi(event)) return;
    if (!this.highlighterMode) {
      this.closeSelectionBar();
      return;
    }

    const sel = this.win.getSelection?.();
    if (!sel || sel.isCollapsed || !sel.toString().trim()) {
      this.closeSelectionBar();
      return;
    }

    const range = sel.getRangeAt(0);
    const rect = this.getPrimaryRectForRange(range);
    if (rect.width > 0 || rect.height > 0) {
      this.openSelectionBar(rect);
    }
  };

  private readonly handleKeyDown = (event: KeyboardEvent): void => {
    if (event.key === 'Escape') {
      this.closeNotePopover();
      this.closeSelectionBar();
    }
  };
}
