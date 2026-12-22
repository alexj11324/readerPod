import { useEffect, useState } from 'react';
import { Bookmark, Check, ExternalLink } from 'lucide-react';
import { AppShell } from '../components/AppShell';
import { sanitizeLinkHref } from '../lib/highlightRenderer';
import { useApi } from '../lib/useApi';
import { useToast } from '../lib/toast';
import type { DiscoverCard, DiscoverSection } from '../types/api';

export function DiscoverPage() {
  const api = useApi();
  const { showToast } = useToast();
  const [sections, setSections] = useState<DiscoverSection[]>([]);
  const [savedUrls, setSavedUrls] = useState<Set<string>>(new Set());
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    setLoading(true);
    api
      .getDiscoverFeed()
      .then((res) => {
        if (!active) return;
        setSections(res.sections || []);
        const initiallySaved = new Set<string>();
        for (const sec of res.sections || []) {
          for (const card of sec.cards || []) {
            if (card.is_saved) initiallySaved.add(card.canonical_url);
          }
        }
        setSavedUrls(initiallySaved);
      })
      .catch((err) => {
        if (active) setError(err instanceof Error ? err.message : 'Unable to load Discover.');
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [api]);

  async function handleSaveCard(card: DiscoverCard) {
    if (savedUrls.has(card.canonical_url)) return;
    setSavedUrls((prev) => new Set(prev).add(card.canonical_url));
    try {
      await api.importUrl({
        url: card.canonical_url,
        saved_via: 'manual',
        tags: card.topics.slice(0, 2),
      });
      showToast('Saved to Queue');
    } catch {
      setSavedUrls((prev) => {
        const next = new Set(prev);
        next.delete(card.canonical_url);
        return next;
      });
      showToast('Unable to save article');
    }
  }

  return (
    <AppShell>
      <header>
        <h1 className="text-[26px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
          Discover
        </h1>
        <p className="mt-1 text-xs text-[var(--text-muted)]">
          Editorial essays and long-form journalism curated for focused reading.
        </p>
      </header>

      {loading ? (
        <div className="mt-6 space-y-8">
          {[0, 1].map((sec) => (
            <div key={sec} className="space-y-3">
              <div className="h-5 w-40 animate-pulse rounded bg-[var(--bg-control)]" />
              <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
                {[0, 1, 2].map((card) => (
                  <div
                    key={card}
                    className="rp-card h-44 animate-pulse bg-[var(--bg-card)]/70"
                  />
                ))}
              </div>
            </div>
          ))}
        </div>
      ) : error ? (
        <div className="rp-card mt-6 p-6 text-center text-sm text-[var(--text-secondary)]">
          {error}
        </div>
      ) : sections.length === 0 ? (
        <div className="rp-card mt-6 py-16 text-center text-sm text-[var(--text-muted)]">
          No Discover recommendations available right now.
        </div>
      ) : (
        <div className="mt-6 space-y-9">
          {sections.map((section) => (
            <section key={section.section_key}>
              <div className="mb-3.5 px-0.5">
                <h2 className="text-[17px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
                  {section.title}
                </h2>
                {section.subtitle && (
                  <p className="mt-0.5 text-xs text-[var(--text-muted)]">{section.subtitle}</p>
                )}
              </div>

              <div className="flex gap-4 overflow-x-auto pb-2 snap-x">
                {section.cards.map((card) => {
                  const isSaved = savedUrls.has(card.canonical_url);
                  const authorNames = card.authors.map((a) => a.name).join(', ');
                  return (
                    <article
                      key={card.catalog_item_id}
                      className="rp-card flex w-[300px] shrink-0 snap-start flex-col justify-between p-4 shadow-xs transition-colors hover:border-[var(--border-strong)]"
                    >
                      <div>
                        <div className="flex items-center justify-between gap-2 text-[11px] font-semibold text-[var(--text-muted)]">
                          <span className="truncate uppercase tracking-[0.04em]">
                            {card.source_name || card.source_domain}
                          </span>
                          <span className="shrink-0 tabular-nums">
                            {card.reading_time_minutes} min
                          </span>
                        </div>

                        <h3 className="mt-2 font-editorial text-[17.5px] font-semibold leading-[1.3] tracking-[-0.015em] text-[var(--text-primary)]">
                          {card.title}
                        </h3>

                        {card.summary && (
                          <p className="mt-2 line-clamp-3 text-[12.5px] leading-relaxed text-[var(--text-secondary)]">
                            {card.summary}
                          </p>
                        )}
                      </div>

                      <div className="mt-4 flex items-center justify-between gap-2 border-t border-[var(--border-hairline)] pt-3">
                        <span className="truncate text-[11.5px] text-[var(--text-muted)]">
                          {authorNames || card.reason.label}
                        </span>
                        <div className="flex shrink-0 items-center gap-1.5">
                          {sanitizeLinkHref(card.canonical_url) && (
                            <a
                              href={sanitizeLinkHref(card.canonical_url)!}
                              target="_blank"
                              rel="noopener noreferrer"
                              aria-label={`Open ${card.title}`}
                              className="rounded-full p-1.5 text-[var(--text-muted)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                            >
                              <ExternalLink className="h-3.5 w-3.5" />
                            </a>
                          )}
                          <button
                            type="button"
                            onClick={() => void handleSaveCard(card)}
                            disabled={isSaved}
                            className={[
                              'inline-flex items-center gap-1 rounded-full px-3 py-1 text-xs font-semibold transition-colors',
                              isSaved
                                ? 'bg-[var(--bg-subtle)] text-[var(--text-muted)]'
                                : 'bg-[var(--text-primary)] text-[var(--bg-card)] hover:opacity-90 active:scale-95',
                            ].join(' ')}
                          >
                            {isSaved ? (
                              <>
                                <Check className="h-3 w-3" />
                                Saved
                              </>
                            ) : (
                              <>
                                <Bookmark className="h-3 w-3" />
                                Save
                              </>
                            )}
                          </button>
                        </div>
                      </div>
                    </article>
                  );
                })}
              </div>
            </section>
          ))}
        </div>
      )}
    </AppShell>
  );
}
