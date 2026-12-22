import { useEffect } from 'react';
import { BookmarkPlus, Highlighter, Keyboard, ShieldCheck, X } from 'lucide-react';

interface BrowserSaveGuideModalProps {
  open: boolean;
  onClose: () => void;
}

/**
 * Browser-neutral setup & workflow guide for the ReaderPod Browser Extension
 * (supports Chrome, Brave, Edge, Arc and other Chromium-based browsers).
 */
export function BrowserSaveGuideModal({ open, onClose }: BrowserSaveGuideModalProps) {
  useEffect(() => {
    if (!open) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [open, onClose]);

  if (!open) return null;

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby="browser-save-guide-title"
      data-testid="browser-save-guide-modal"
      className="fixed inset-0 z-50 flex items-center justify-center p-4"
    >
      <div
        className="fixed inset-0 bg-black/35 backdrop-blur-[2px]"
        onClick={onClose}
      />
      <div className="rp-card relative z-10 w-full max-w-[500px] p-6 shadow-2xl">
        <div className="flex items-start justify-between gap-3">
          <div className="flex items-center gap-3">
            <img
              src="/app-icon.png"
              alt="ReaderPod"
              width={40}
              height={40}
              className="h-10 w-10 shrink-0 rounded-xl object-cover ring-1 ring-black/10 dark:ring-white/15"
            />
            <div>
              <h2
                id="browser-save-guide-title"
                className="text-[17px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]"
              >
                Save from your browser
              </h2>
              <p className="mt-0.5 text-xs text-[var(--text-muted)]">
                Works in Chrome, Brave, Edge, Arc, and other Chromium browsers
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close guide"
            className="rounded-full p-1.5 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        <ol className="mt-5 space-y-3.5">
          <li className="flex items-start gap-3 rounded-xl bg-[var(--bg-subtle)] p-3.5">
            <div className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-card)] text-[var(--accent-link)] ring-1 ring-[var(--border-hairline)]">
              <ShieldCheck className="h-4 w-4" />
            </div>
            <div>
              <div className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                1. Connect with one-click OAuth 2.0
              </div>
              <p className="mt-0.5 text-xs leading-relaxed text-[var(--text-secondary)]">
                Pin the ReaderPod Browser Extension to your toolbar and click <strong>Sign in with ReaderPod</strong>. Access is authorized securely with PKCE — no manual tokens to copy or paste.
              </p>
            </div>
          </li>

          <li className="flex items-start gap-3 rounded-xl bg-[var(--bg-subtle)] p-3.5">
            <div className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-card)] text-[var(--accent-link)] ring-1 ring-[var(--border-hairline)]">
              <BookmarkPlus className="h-4 w-4" />
            </div>
            <div>
              <div className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                2. Save any page in one click
              </div>
              <p className="mt-0.5 text-xs leading-relaxed text-[var(--text-secondary)]">
                Click the ReaderPod toolbar icon or press{' '}
                <kbd className="font-code rounded bg-[var(--bg-card)] px-1.5 py-0.5 text-[11px] ring-1 ring-[var(--border-hairline)]">
                  Alt+Shift+S
                </kbd>{' '}
                to send articles to your Queue, add tags, or privately save pages you are signed in to.
              </p>
            </div>
          </li>

          <li className="flex items-start gap-3 rounded-xl bg-[var(--bg-subtle)] p-3.5">
            <div className="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-card)] text-[var(--accent-link)] ring-1 ring-[var(--border-hairline)]">
              <Highlighter className="h-4 w-4" />
            </div>
            <div>
              <div className="text-[13.5px] font-semibold text-[var(--text-primary)]">
                3. Highlight directly on the open web
              </div>
              <p className="mt-0.5 text-xs leading-relaxed text-[var(--text-secondary)]">
                Select any passage on a webpage and choose <strong>Highlight to ReaderPod</strong> from the right-click menu or press{' '}
                <kbd className="font-code rounded bg-[var(--bg-card)] px-1.5 py-0.5 text-[11px] ring-1 ring-[var(--border-hairline)]">
                  Alt+Shift+H
                </kbd>
                . Highlights and notes sync automatically across Web, iPhone, and iPad.
              </p>
            </div>
          </li>
        </ol>

        <div className="mt-5 flex items-center justify-between border-t border-[var(--border-hairline)] pt-4">
          <div className="inline-flex items-center gap-1.5 text-[11.5px] text-[var(--text-muted)]">
            <Keyboard className="h-3.5 w-3.5" />
            <span>Shortcuts can be customized in your browser’s extension settings.</span>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-full bg-[var(--text-primary)] px-4 py-1.5 text-xs font-semibold text-[var(--bg-card)] transition-opacity hover:opacity-90"
          >
            Done
          </button>
        </div>
      </div>
    </div>
  );
}
