import { useEffect, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { AppShell } from '../components/AppShell';
import {
  compactSourceLabel,
  getDiscoverCardKey,
  nonDuplicatedSummary,
  planDiscoverSection,
  primaryAuthorLabel,
} from '../lib/discoverLayout';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { sanitizeHttpUrl } from '../lib/highlightRenderer';
import { useApi } from '../lib/useApi';
import type { DiscoverCard, DiscoverSection } from '../types/api';

const DISCOVER_PREVIEW_STORAGE_KEY = 'readerpod.discoverPreview';

function PublisherIdentity({
  card,
  size = 'sm',
}: {
  card: DiscoverCard;
  size?: 'sm' | 'md';
}) {
  const [iconFailed, setIconFailed] = useState(false);
  const label = compactSourceLabel(card);
  const iconUrl = !iconFailed ? sanitizeHttpUrl(card.publisher_icon_url) : null;
  const monogram = getDomainMonogram(card.source_domain, label);
  const monogramStyle = getDomainMonogramStyle(card.source_domain);
  const dim = size === 'md' ? 'h-5 w-5 text-[10px]' : 'h-4 w-4 text-[9px]';

  return (
    <span className="inline-flex min-w-0 items-center gap-2">
      {iconUrl ? (
        <img
          src={iconUrl}
          alt=""
          aria-hidden="true"
          referrerPolicy="no-referrer"
          loading="lazy"
          onError={() => setIconFailed(true)}
          className={`${dim} shrink-0 rounded-[4px] object-cover ring-1 ring-inset ring-black/8 dark:ring-white/10`}
        />
      ) : (
        <span
          aria-hidden="true"
          className={[
            dim,
            'inline-flex shrink-0 items-center justify-center rounded-[4px] font-semibold select-none ring-1 ring-inset ring-black/6 dark:ring-white/10',
            monogramStyle,
          ].join(' ')}
        >
          {monogram}
        </span>
      )}
      <span className="truncate text-[12px] font-medium text-[var(--text-secondary)]">
        {label}
      </span>
    </span>
  );
}

/**
 * Editorial Discover Page (aligned with ReaderPod iOS `DiscoverAdaptiveLayoutPlanner`
 * & desktop magazine craft):
 * - Lead Wide Hero Feature (2-col editorial split) at the top of `Top Stories`
 * - Responsive 3-column magazine photo grid with unobstructed `16:10` cover photography
 * - Full-width un-boxed editorial text rows for coverless or broken-image articles
 * - ZERO Save / Share / External-Link buttons on Discover cards; clicking any card opens
 *   the full Reader preview where Save to Queue, Share, and Highlight belong.
 */
export function DiscoverPage() {
  const api = useApi();
  const navigate = useNavigate();
  const [sections, setSections] = useState<DiscoverSection[]>([]);
  const [failedCovers, setFailedCovers] = useState<Set<string>>(() => new Set());
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setError(null);
    api
      .getDiscoverFeed()
      .then((res) => {
        if (!active) return;
        setSections(res.sections || []);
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

  function markCoverFailed(card: DiscoverCard) {
    const key = getDiscoverCardKey(card);
    setFailedCovers((prev) => {
      if (prev.has(key)) return prev;
      const next = new Set(prev);
      next.add(key);
      return next;
    });
  }

  function openDiscoverCard(card: DiscoverCard) {
    try {
      sessionStorage.setItem(DISCOVER_PREVIEW_STORAGE_KEY, JSON.stringify(card));
    } catch {
      // ignore storage quota errors
    }
    navigate(`/discover/read?url=${encodeURIComponent(card.canonical_url)}`, {
      state: { discoverCard: card },
    });
  }

  return (
    <AppShell maxWidthClass="max-w-[1080px]">
      <header className="pb-6">
        <h1 className="text-[28px] font-bold tracking-[-0.025em] text-[var(--text-primary)]">
          Discover
        </h1>
        <p className="mt-1 text-[13.5px] text-[var(--text-muted)]">
          Editorial essays and long-form journalism curated for focused reading.
        </p>
      </header>

      {loading ? (
        <div className="space-y-12" aria-busy="true" aria-label="Loading Discover">
          {/* Hero split skeleton */}
          <div className="grid grid-cols-1 items-center gap-7 lg:grid-cols-12 lg:gap-9">
            <div className="aspect-[16/10] animate-pulse rounded-2xl bg-[var(--bg-subtle)] lg:col-span-7" />
            <div className="space-y-3 lg:col-span-5">
              <div className="h-3.5 w-28 animate-pulse rounded bg-[var(--bg-subtle)]" />
              <div className="h-7 w-full animate-pulse rounded bg-[var(--bg-subtle)]" />
              <div className="h-7 w-4/5 animate-pulse rounded bg-[var(--bg-subtle)]" />
              <div className="h-4 w-full animate-pulse rounded bg-[var(--bg-subtle)]" />
              <div className="h-4 w-3/4 animate-pulse rounded bg-[var(--bg-subtle)]" />
            </div>
          </div>

          {/* 3-col magazine grid skeleton */}
          <div className="grid grid-cols-1 gap-x-7 gap-y-10 md:grid-cols-2 xl:grid-cols-3">
            {[0, 1, 2].map((idx) => (
              <div key={idx} className="space-y-3">
                <div className="aspect-[16/10] animate-pulse rounded-xl bg-[var(--bg-subtle)]" />
                <div className="h-3 w-24 animate-pulse rounded bg-[var(--bg-subtle)]" />
                <div className="h-5 w-11/12 animate-pulse rounded bg-[var(--bg-subtle)]" />
                <div className="h-4 w-4/5 animate-pulse rounded bg-[var(--bg-subtle)]" />
              </div>
            ))}
          </div>
        </div>
      ) : error ? (
        <div className="border-t border-[var(--border-hairline)] py-12 text-center text-sm text-[var(--text-secondary)]">
          {error}
        </div>
      ) : sections.length === 0 ? (
        <div className="border-t border-[var(--border-hairline)] py-16 text-center text-sm text-[var(--text-muted)]">
          No Discover recommendations available right now.
        </div>
      ) : (
        <div className="space-y-14" data-testid="discover-sections">
          {sections.map((section, sectionIndex) => {
            const planned = planDiscoverSection(
              section.cards || [],
              section.section_key,
              failedCovers,
            );
            const hasContent =
              Boolean(planned.leadHero) ||
              planned.visualGrid.length > 0 ||
              planned.editorialText.length > 0;
            if (!hasContent) return null;

            return (
              <section
                key={section.section_key}
                data-testid={`discover-section-${section.section_key}`}
                className={
                  sectionIndex > 0 ? 'border-t border-[var(--border-hairline)] pt-10' : ''
                }
              >
                <div className="mb-6">
                  <h2 className="text-[19px] font-bold tracking-[-0.02em] text-[var(--text-primary)]">
                    {section.title}
                  </h2>
                  {section.subtitle && (
                    <p className="mt-0.5 text-[13px] text-[var(--text-muted)]">
                      {section.subtitle}
                    </p>
                  )}
                </div>

                {/* 1. Lead Wide Hero Feature (2-Column Editorial Magazine Split) */}
                {planned.leadHero && (() => {
                  const hero = planned.leadHero;
                  const heroKey = getDiscoverCardKey(hero);
                  const heroCoverSrc = sanitizeHttpUrl(hero.cover_image_url);
                  if (!heroCoverSrc) return null;
                  const heroSummary = nonDuplicatedSummary(hero.summary, hero.title);
                  const heroAuthor = primaryAuthorLabel(hero);
                  const heroSource = compactSourceLabel(hero);
                  const showAuthor =
                    heroAuthor && heroAuthor.toLowerCase() !== heroSource.toLowerCase();

                  return (
                    <article
                      key={heroKey}
                      data-testid="discover-lead-hero"
                      className={
                        planned.visualGrid.length > 0 || planned.editorialText.length > 0
                          ? 'mb-10 border-b border-[var(--border-hairline)] pb-10'
                          : ''
                      }
                    >
                      <button
                        type="button"
                        onClick={() => openDiscoverCard(hero)}
                        data-testid={`discover-card-${heroKey}`}
                        className="group grid w-full grid-cols-1 items-center gap-6 text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)] focus-visible:ring-offset-4 focus-visible:ring-offset-[var(--bg-canvas)] lg:grid-cols-12 lg:gap-9"
                      >
                        <div className="overflow-hidden rounded-2xl bg-[var(--bg-subtle)] ring-1 ring-inset ring-black/6 dark:ring-white/10 lg:col-span-7">
                          <div className="aspect-[16/10] w-full overflow-hidden">
                            <img
                              src={heroCoverSrc}
                              alt=""
                              referrerPolicy="no-referrer"
                              onError={() => markCoverFailed(hero)}
                              className="h-full w-full object-cover transition-transform duration-300 ease-out group-hover:scale-[1.02]"
                            />
                          </div>
                        </div>

                        <div className="min-w-0 lg:col-span-5">
                          <PublisherIdentity card={hero} size="md" />

                          <h3 className="mt-3 font-editorial text-[26px] font-bold leading-[1.18] tracking-[-0.02em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)] sm:text-[30px]">
                            {hero.title}
                          </h3>

                          {heroSummary && (
                            <p className="mt-3 line-clamp-3 text-[15px] leading-[1.6] text-[var(--text-secondary)]">
                              {heroSummary}
                            </p>
                          )}

                          <div className="mt-4 flex flex-wrap items-center gap-x-2 gap-y-1 text-[12.5px] text-[var(--text-muted)]">
                            {showAuthor && (
                              <>
                                <span className="font-medium text-[var(--text-secondary)]">
                                  {heroAuthor}
                                </span>
                                <span aria-hidden="true">·</span>
                              </>
                            )}
                            {hero.reading_time_minutes > 0 && (
                              <span className="tabular-nums">
                                {hero.reading_time_minutes} min read
                              </span>
                            )}
                          </div>
                        </div>
                      </button>
                    </article>
                  );
                })()}

                {/* 2. Responsive 3-Column Magazine Grid (Unobstructed 16:10 Photography) */}
                {planned.visualGrid.length > 0 && (
                  <div
                    data-testid={`discover-visual-grid-${section.section_key}`}
                    className="grid grid-cols-1 gap-x-7 gap-y-10 md:grid-cols-2 xl:grid-cols-3"
                  >
                    {planned.visualGrid.map((card) => {
                      const key = getDiscoverCardKey(card);
                      const coverSrc = sanitizeHttpUrl(card.cover_image_url);
                      if (!coverSrc) return null;
                      const summary = nonDuplicatedSummary(card.summary, card.title);
                      return (
                        <article key={key} className="min-w-0">
                          <button
                            type="button"
                            onClick={() => openDiscoverCard(card)}
                            data-testid={`discover-card-${key}`}
                            className="group flex w-full flex-col text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)] focus-visible:ring-offset-4 focus-visible:ring-offset-[var(--bg-canvas)]"
                          >
                            <div className="aspect-[16/10] w-full overflow-hidden rounded-xl bg-[var(--bg-subtle)] ring-1 ring-inset ring-black/6 dark:ring-white/10">
                              <img
                                src={coverSrc}
                                alt=""
                                referrerPolicy="no-referrer"
                                loading="lazy"
                                onError={() => markCoverFailed(card)}
                                className="h-full w-full object-cover transition-transform duration-300 ease-out group-hover:scale-[1.02]"
                              />
                            </div>

                            <div className="mt-3.5 flex items-center justify-between gap-2">
                              <PublisherIdentity card={card} />
                              {card.reading_time_minutes > 0 && (
                                <span className="shrink-0 text-[11.5px] tabular-nums text-[var(--text-faint)]">
                                  {card.reading_time_minutes} min
                                </span>
                              )}
                            </div>

                            <h3 className="mt-2 line-clamp-3 font-editorial text-[18px] font-semibold leading-[1.3] tracking-[-0.015em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)]">
                              {card.title}
                            </h3>

                            {summary && (
                              <p className="mt-1.5 line-clamp-2 text-[13.5px] leading-[1.55] text-[var(--text-secondary)]">
                                {summary}
                              </p>
                            )}
                          </button>
                        </article>
                      );
                    })}
                  </div>
                )}

                {/* 3. Coverless / Fallback Editorial Text Rows (Full-Width Hairline Rows, Zero Placeholders) */}
                {planned.editorialText.length > 0 && (
                  <div
                    data-testid={`discover-text-rows-${section.section_key}`}
                    className={[
                      'divide-y divide-[var(--border-hairline)] border-t border-[var(--border-hairline)]',
                      planned.visualGrid.length > 0 ? 'mt-10' : '',
                    ].join(' ')}
                  >
                    {planned.editorialText.map((card) => {
                      const key = getDiscoverCardKey(card);
                      const summary = nonDuplicatedSummary(card.summary, card.title);
                      const author = primaryAuthorLabel(card);
                      const source = compactSourceLabel(card);
                      const showAuthor =
                        author && author.toLowerCase() !== source.toLowerCase();

                      return (
                        <article key={key} className="py-5 first:pt-5">
                          <button
                            type="button"
                            onClick={() => openDiscoverCard(card)}
                            data-testid={`discover-card-${key}`}
                            className="group block w-full rounded-xl px-2 py-1 -mx-2 text-left transition-colors hover:bg-[var(--bg-hover)] focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]"
                          >
                            <div className="flex flex-wrap items-center gap-x-2 gap-y-1 text-[12px] text-[var(--text-muted)]">
                              <PublisherIdentity card={card} />
                              {showAuthor && (
                                <>
                                  <span aria-hidden="true">·</span>
                                  <span>{author}</span>
                                </>
                              )}
                              {card.reading_time_minutes > 0 && (
                                <>
                                  <span aria-hidden="true">·</span>
                                  <span className="tabular-nums">
                                    {card.reading_time_minutes} min read
                                  </span>
                                </>
                              )}
                            </div>

                            <h3 className="mt-2 font-editorial text-[19px] font-semibold leading-[1.3] tracking-[-0.015em] text-[var(--text-primary)] transition-colors group-hover:text-[var(--accent-link)]">
                              {card.title}
                            </h3>

                            {summary && (
                              <p className="mt-1.5 max-w-[70ch] line-clamp-2 text-[14px] leading-[1.55] text-[var(--text-secondary)]">
                                {summary}
                              </p>
                            )}
                          </button>
                        </article>
                      );
                    })}
                  </div>
                )}
              </section>
            );
          })}
        </div>
      )}
    </AppShell>
  );
}
