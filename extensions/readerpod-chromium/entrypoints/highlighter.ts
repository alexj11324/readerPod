import { defineUnlistedScript } from 'wxt/utils/define-unlisted-script';
import { OpenWebHighlightEngine } from '../lib/highlight-engine';
import { sendMessage } from '../lib/messaging';
import type { ExtensionHighlight } from '../lib/types';

interface TabCommandMessage {
  type:
    | 'READERPOD_HIGHLIGHT_SELECTION'
    | 'READERPOD_SHOW_TOAST'
    | 'READERPOD_SET_HIGHLIGHTER_MODE'
    | 'READERPOD_RESTORE_HIGHLIGHTS';
  openNote?: boolean;
  message?: string;
  variant?: 'success' | 'info' | 'error';
  enabled?: boolean;
  highlights?: ExtensionHighlight[];
}

declare global {
  interface Window {
    __readerpodHighlighterInstance?: OpenWebHighlightEngine;
    __readerpodHighlighterInitialized?: boolean;
  }
}

export default defineUnlistedScript(() => {
  if (window.__readerpodHighlighterInitialized && window.__readerpodHighlighterInstance) {
    return;
  }
  window.__readerpodHighlighterInitialized = true;

  let engine!: OpenWebHighlightEngine;
  engine = new OpenWebHighlightEngine(document, {
    onCreateHighlight: async (selector, opts): Promise<ExtensionHighlight | null> => {
      try {
        const res = await sendMessage('createHighlight', {
          url: window.location.href,
          page_title: document.title || undefined,
          quoted_text: selector.exact,
          prefix_context: selector.prefix,
          suffix_context: selector.suffix,
          note_body: '',
          color: opts.color,
          web_selector: selector,
        });
        if (res.authExpired) {
          engine.showToast('Session expired. Click ReaderPod to sign in again.', 'error');
          return null;
        }
        if (!res.ok) {
          engine.showToast(res.error ?? 'Could not save highlight.', 'error');
          return null;
        }
        if (res.queued && !res.highlight) {
          engine.showToast('Offline — highlight queued to sync.', 'info');
          return null;
        }
        return res.highlight ?? null;
      } catch {
        engine.showToast('Could not reach ReaderPod extension.', 'error');
        return null;
      }
    },

    onUpdateHighlight: async (highlightId, patch): Promise<ExtensionHighlight | null> => {
      try {
        const res = await sendMessage('updateHighlight', {
          highlightId,
          ...(patch.note_body !== undefined ? { note_body: patch.note_body } : {}),
          ...(patch.color !== undefined ? { color: patch.color } : {}),
          url: window.location.href,
        });
        if (res.authExpired) {
          engine.showToast('Session expired. Click ReaderPod to sign in again.', 'error');
          return null;
        }
        if (!res.ok) {
          engine.showToast(res.error ?? 'Could not update highlight.', 'error');
          return null;
        }
        if (res.highlight) return res.highlight;
        const existing = engine.getActiveHighlight(highlightId);
        return existing
          ? {
              ...existing,
              ...(patch.note_body !== undefined ? { note_body: patch.note_body } : {}),
              ...(patch.color !== undefined ? { color: patch.color } : {}),
            }
          : null;
      } catch {
        engine.showToast('Could not update highlight.', 'error');
        return null;
      }
    },

    onDeleteHighlight: async (highlightId): Promise<boolean> => {
      try {
        const res = await sendMessage('deleteHighlight', {
          highlightId,
          url: window.location.href,
        });
        if (res.authExpired) {
          engine.showToast('Session expired. Click ReaderPod to sign in again.', 'error');
          return false;
        }
        if (!res.ok) {
          engine.showToast(res.error ?? 'Could not delete highlight.', 'error');
          return false;
        }
        return true;
      } catch {
        engine.showToast('Could not delete highlight.', 'error');
        return false;
      }
    },
  });

  engine.init();
  window.__readerpodHighlighterInstance = engine;

  chrome.runtime.onMessage.addListener((rawMsg: unknown, _sender, sendResponse) => {
    if (!rawMsg || typeof rawMsg !== 'object') return false;
    const msg = rawMsg as TabCommandMessage;

    switch (msg.type) {
      case 'READERPOD_HIGHLIGHT_SELECTION': {
        void engine
          .highlightCurrentSelection({ openNote: Boolean(msg.openNote) })
          .then((hl) => sendResponse({ ok: Boolean(hl), highlight: hl ?? null }))
          .catch(() => sendResponse({ ok: false }));
        return true;
      }
      case 'READERPOD_SHOW_TOAST': {
        engine.showToast(msg.message ?? 'Saved to ReaderPod', msg.variant ?? 'success');
        sendResponse({ ok: true });
        return false;
      }
      case 'READERPOD_SET_HIGHLIGHTER_MODE': {
        engine.setHighlighterMode(Boolean(msg.enabled));
        sendResponse({ ok: true, enabled: engine.isHighlighterMode() });
        return false;
      }
      case 'READERPOD_RESTORE_HIGHLIGHTS': {
        const result = engine.restoreHighlights(msg.highlights ?? []);
        sendResponse({ ok: true, ...result });
        return false;
      }
      default:
        return false;
    }
  });

  // On page load (e.g. when auto-restore dynamic content script fires on revisit),
  // ask Background SW to fetch & return persisted highlights for this URL.
  void sendMessage('restoreHighlightsForPage', { url: window.location.href })
    .then((res) => {
      if (!res?.ok || !res.authenticated) return;
      if (res.highlighterMode) {
        engine.setHighlighterMode(true);
      }
      if (Array.isArray(res.highlights) && res.highlights.length > 0) {
        engine.restoreHighlights(res.highlights);
      }
    })
    .catch(() => {
      // Ignore if SW is unavailable or signed out
    });
});
