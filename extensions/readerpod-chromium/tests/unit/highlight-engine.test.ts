import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  EXTENSION_UI_HOST_ID,
  getHighlightRegistryKey,
  OpenWebHighlightEngine,
} from '../../lib/highlight-engine';
import type { ExtensionHighlight, HighlightColor } from '../../lib/types';

class FakeHighlight {
  readonly ranges: AbstractRange[];
  constructor(...ranges: AbstractRange[]) {
    this.ranges = ranges;
  }
  get size(): number {
    return this.ranges.length;
  }
}

describe('OpenWebHighlightEngine (Zero-DOM-Mutation 4-Color CSS.highlights + ADR-0047 Dotted Notes)', () => {
  let fakeRegistry: Map<string, FakeHighlight>;

  beforeEach(() => {
    fakeRegistry = new Map<string, FakeHighlight>();
    Object.defineProperty(globalThis, 'Highlight', {
      value: FakeHighlight,
      configurable: true,
      writable: true,
    });
    Object.defineProperty(globalThis, 'CSS', {
      value: { highlights: fakeRegistry },
      configurable: true,
      writable: true,
    });
    document.body.innerHTML = `
      <article id="article">
        <h1>Calm Web Highlighting</h1>
        <p id="p1">ReaderPod renders yellow, blue, green, and pink highlights using CSS.highlights without modifying article DOM nodes.</p>
      </article>
    `;
  });

  afterEach(() => {
    document.body.innerHTML = '';
  });

  it('restores 4-color highlights via CSS.highlights without mutating article DOM and separates plain vs dotted-note sets', () => {
    const engine = new OpenWebHighlightEngine(document, {
      onCreateHighlight: vi.fn(),
      onUpdateHighlight: vi.fn(),
      onDeleteHighlight: vi.fn(),
    });

    const articleEl = document.getElementById('article')!;
    const beforeHtml = articleEl.innerHTML;

    const highlights: ExtensionHighlight[] = [
      {
        id: 'hl-yellow',
        quoted_text: 'yellow,',
        note_body: '',
        color: 'yellow',
      },
      {
        id: 'hl-blue-noted',
        quoted_text: 'blue,',
        note_body: 'Dotted blue note',
        color: 'blue',
      },
      {
        id: 'hl-green',
        quoted_text: 'green,',
        note_body: '',
        color: 'green',
      },
      {
        id: 'hl-pink-noted',
        quoted_text: 'pink highlights',
        note_body: 'Dotted pink note',
        color: 'pink',
      },
    ];

    const res = engine.restoreHighlights(highlights);
    expect(res).toEqual({ restored: 4, unresolved: 0 });

    // ZERO DOM mutation on the article!
    expect(articleEl.innerHTML).toBe(beforeHtml);
    expect(articleEl.querySelectorAll('mark, span').length).toBe(0);

    // Properly split across the 4 colors and plain vs noted (dotted underline) groups
    expect(fakeRegistry.get(getHighlightRegistryKey('yellow', false))?.size).toBe(1);
    expect(fakeRegistry.get(getHighlightRegistryKey('blue', true))?.size).toBe(1);
    expect(fakeRegistry.get(getHighlightRegistryKey('green', false))?.size).toBe(1);
    expect(fakeRegistry.get(getHighlightRegistryKey('pink', true))?.size).toBe(1);

    engine.destroy();
  });

  it('opens Shadow DOM popover to switch highlight color across 4 palette dots, save dotted note, and delete highlight', async () => {
    let currentColor: HighlightColor = 'yellow';
    let currentNote = '';

    const onUpdateHighlight = vi.fn(
      async (
        id: string,
        patch: { note_body?: string; color?: HighlightColor },
      ): Promise<ExtensionHighlight> => {
        if (patch.color !== undefined) currentColor = patch.color;
        if (patch.note_body !== undefined) currentNote = patch.note_body;
        return {
          id,
          quoted_text: 'without modifying article DOM nodes',
          note_body: currentNote,
          color: currentColor,
        };
      },
    );
    const onDeleteHighlight = vi.fn(async () => true);

    const engine = new OpenWebHighlightEngine(document, {
      onCreateHighlight: vi.fn(),
      onUpdateHighlight,
      onDeleteHighlight,
    });

    engine.restoreHighlights([
      {
        id: 'hl-plain',
        quoted_text: 'without modifying article DOM nodes',
        note_body: '',
        color: 'yellow',
      },
    ]);

    expect(fakeRegistry.get(getHighlightRegistryKey('yellow', false))?.size).toBe(1);

    // Open popover anchored to a rect
    const rect = new DOMRect(40, 120, 220, 20);
    engine.openNotePopover('hl-plain', rect, true);

    const host = document.getElementById(EXTENSION_UI_HOST_ID)!;
    expect(host.shadowRoot).not.toBeNull();

    // Switch color to blue using Shadow DOM color dot
    const blueBtn = host.shadowRoot!.querySelector(
      '[data-testid="readerpod-color-btn-blue"]',
    ) as HTMLButtonElement;
    blueBtn.click();

    await vi.waitFor(() => {
      expect(onUpdateHighlight).toHaveBeenCalledWith('hl-plain', { color: 'blue' });
    });
    expect(fakeRegistry.get(getHighlightRegistryKey('yellow', false))).toBeUndefined();
    expect(fakeRegistry.get(getHighlightRegistryKey('blue', false))?.size).toBe(1);

    // Save note -> transitions to blue dotted-underline noted bucket
    const input = host.shadowRoot!.querySelector(
      '[data-testid="readerpod-highlight-note-input"]',
    ) as HTMLTextAreaElement;
    const saveBtn = host.shadowRoot!.querySelector(
      '[data-testid="readerpod-highlight-save-note-btn"]',
    ) as HTMLButtonElement;

    input.value = 'Attached key reflection';
    saveBtn.click();

    await vi.waitFor(() => {
      expect(onUpdateHighlight).toHaveBeenCalledWith('hl-plain', {
        note_body: 'Attached key reflection',
        color: 'blue',
      });
    });

    expect(fakeRegistry.get(getHighlightRegistryKey('blue', false))).toBeUndefined();
    expect(fakeRegistry.get(getHighlightRegistryKey('blue', true))?.size).toBe(1);

    // Re-open popover and delete highlight
    engine.openNotePopover('hl-plain', rect, false);
    const deleteBtn = host.shadowRoot!.querySelector(
      '[data-testid="readerpod-highlight-delete-btn"]',
    ) as HTMLButtonElement;
    deleteBtn.click();

    await vi.waitFor(() => {
      expect(onDeleteHighlight).toHaveBeenCalledWith('hl-plain');
    });
    expect(engine.getActiveCount()).toBe(0);
    expect(fakeRegistry.get(getHighlightRegistryKey('blue', true))).toBeUndefined();

    engine.destroy();
  });

  it('stays non-intrusive by default (Highlighter Mode OFF) until explicitly enabled', () => {
    const engine = new OpenWebHighlightEngine(document, {
      onCreateHighlight: vi.fn(),
      onUpdateHighlight: vi.fn(),
      onDeleteHighlight: vi.fn(),
    });
    engine.init();

    expect(engine.isHighlighterMode()).toBe(false);
    engine.setHighlighterMode(true);
    expect(engine.isHighlighterMode()).toBe(true);
    engine.setHighlighterMode(false);
    expect(engine.isHighlighterMode()).toBe(false);

    engine.destroy();
  });
});
