import React, { useEffect, useRef, useState } from 'react';
import { Link2, Loader2, X } from 'lucide-react';
import { useApi } from '../lib/useApi';
import type { LibraryItem } from '../types/api';

interface SaveUrlModalProps {
  open: boolean;
  onClose: () => void;
  onSaved: (item: LibraryItem, deduplicated: boolean) => void;
}

export function SaveUrlModal({ open, onClose, onSaved }: SaveUrlModalProps) {
  const api = useApi();
  const inputRef = useRef<HTMLInputElement>(null);
  const [url, setUrl] = useState('');
  const [tagsRaw, setTagsRaw] = useState('');
  const [note, setNote] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    setError(null);
    const timer = window.setTimeout(() => inputRef.current?.focus(), 20);
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => {
      window.clearTimeout(timer);
      window.removeEventListener('keydown', onKeyDown);
    };
  }, [open, onClose]);

  if (!open) return null;

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    const cleanedUrl = url.trim();
    if (!cleanedUrl) {
      setError('Enter or paste a web link to save.');
      return;
    }
    try {
      const parsed = new URL(cleanedUrl);
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
        setError('URL must start with https:// or http://.');
        return;
      }
    } catch {
      setError('Please enter a valid URL (including https://).');
      return;
    }

    const tags = tagsRaw
      .split(',')
      .map((t) => t.trim().toLowerCase())
      .filter(Boolean);

    setSubmitting(true);
    setError(null);
    try {
      const res = await api.importUrl({
        url: cleanedUrl,
        saved_via: 'manual',
        tags,
        note: note.trim(),
      });
      setUrl('');
      setTagsRaw('');
      setNote('');
      onSaved(res.library_item, res.deduplicated);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to save this link right now.');
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby="save-url-title"
      className="fixed inset-0 z-50 flex items-center justify-center p-4"
    >
      <div
        className="fixed inset-0 bg-black/40 backdrop-blur-[2px]"
        onClick={onClose}
      />
      <div className="rp-card relative z-10 w-full max-w-[460px] p-5 shadow-[var(--shadow-popover)]">
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-2">
            <Link2 className="h-4 w-4 text-[var(--accent-link)]" />
            <h2
              id="save-url-title"
              className="text-[15.5px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]"
            >
              Enter or paste a link
            </h2>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close save dialog"
            className="rounded-full p-1.5 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="mt-4 space-y-3.5">
          <div>
            <label
              htmlFor="save-url-input"
              className="block text-xs font-medium text-[var(--text-secondary)]"
            >
              Article URL
            </label>
            <input
              ref={inputRef}
              id="save-url-input"
              type="url"
              required
              placeholder="https://example.com/article"
              value={url}
              onChange={(e) => setUrl(e.target.value)}
              className="mt-1.5 w-full rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)] px-3.5 py-2.5 text-sm text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-brand)] focus:bg-[var(--bg-card)] focus:outline-none focus:ring-2 focus:ring-[var(--accent-brand-soft)]"
            />
          </div>

          <div>
            <label
              htmlFor="save-tags-input"
              className="block text-xs font-medium text-[var(--text-secondary)]"
            >
              Tags <span className="font-normal text-[var(--text-faint)]">(optional, comma-separated)</span>
            </label>
            <input
              id="save-tags-input"
              type="text"
              placeholder="essays, design, systems"
              value={tagsRaw}
              onChange={(e) => setTagsRaw(e.target.value)}
              className="mt-1.5 w-full rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)] px-3.5 py-2 text-sm text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-brand)] focus:bg-[var(--bg-card)] focus:outline-none focus:ring-2 focus:ring-[var(--accent-brand-soft)]"
            />
          </div>

          <div>
            <label
              htmlFor="save-note-input"
              className="block text-xs font-medium text-[var(--text-secondary)]"
            >
              Article note <span className="font-normal text-[var(--text-faint)]">(optional)</span>
            </label>
            <textarea
              id="save-note-input"
              rows={2}
              placeholder="Add a note about this article…"
              value={note}
              onChange={(e) => setNote(e.target.value)}
              className="mt-1.5 w-full resize-none rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)] px-3.5 py-2 text-sm text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-brand)] focus:bg-[var(--bg-card)] focus:outline-none focus:ring-2 focus:ring-[var(--accent-brand-soft)]"
            />
          </div>

          {error && (
            <p role="alert" className="text-xs font-medium text-[var(--status-danger-fg)]">
              {error}
            </p>
          )}

          <div className="flex items-center justify-end gap-2 pt-1">
            <button
              type="button"
              onClick={onClose}
              className="rounded-full px-4 py-2 text-xs font-medium text-[var(--text-secondary)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            >
              Cancel
            </button>
            <button
              type="submit"
              disabled={submitting}
              className="inline-flex items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-4 py-2 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-50 active:scale-[0.98]"
            >
              {submitting && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
              Save to Queue
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
