import { useCallback, useEffect, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import {
  BookOpen,
  Compass,
  Flame,
  Headphones,
  RefreshCw,
  Sparkles,
  Star,
  Zap,
} from 'lucide-react';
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

interface ReasonBadgeDescriptor {
  label: string;
  icon: typeof Star;
  toneClass: string;
}

/**
 * Mirrors ReaderPod iOS `DiscoverEditorialCardView.badgeDescriptor` (`DiscoverCardViews.swift`),
 * mapping server reason signals & section kinds to crisp, restrained semantic pills.
 */
function getReasonBadge(
  card: DiscoverCard,
  sectionKey: string,
  isLeadHero = false,
): ReasonBadgeDescriptor | null {
  const reasonType = (card.reason?.reason_type || '').trim().toLowerCase();
  const label = (card.reason?.label || '').trim();
  const lower = label.toLowerCase();
  const host = (card.source_domain || '').replace(/^www\./, '').toLowerCase();

  if ((host === 'x.com' || host === 'twitter.com') && reasonType === 'external_trending') {
    return {
      label: 'Trending on X',
      icon: Flame,
      toneClass:
        'bg-[#4F46E5]/[0.09] text-[#4338CA] dark:bg-[#818CF8]/[0.16] dark:text-[#A5B4FC]',
    };
  }
  if (card.content_kind === 'podcast') {
    return {
      label: 'Podcast Episode',
      icon: Headphones,
      toneClass:
        'bg-[#7C3AED]/[0.09] text-[#6D28D9] dark:bg-[#A78BFA]/[0.16] dark:text-[#C4B5FD]',
    };
  }
  if (sectionKey === 'deep_reads' || reasonType === 'timeless_classic') {
    return {
      label: 'Deep Read',
      icon: BookOpen,
      toneClass:
        'bg-[#0D9488]/[0.09] text-[#0F766E] dark:bg-[#2DD4BF]/[0.16] dark:text-[#5EEAD4]',
    };
  }
  if (
    (sectionKey === 'five_min_reads' || lower.includes('5-min')) &&
    card.reading_time_minutes > 0 &&
    card.reading_time_minutes <= 7
  ) {
    return {
      label: '5-Min Read',
      icon: Zap,
      toneClass:
        'bg-[#D97706]/[0.10] text-[#B45309] dark:bg-[#FBBF24]/[0.16] dark:text-[#FDE68A]',
    };
  }
  if (sectionKey === 'rising' || reasonType === 'external_trending') {
    return {
      label: 'Fresh Pick',
      icon: Flame,
      toneClass:
        'bg-[#E11D48]/[0.085] text-[#BE123C] dark:bg-[#FB7185]/[0.16] dark:text-[#FDA4AF]',
    };
  }
  if (
    (reasonType === 'topic_match' && label) ||
    lower.startsWith('matches ') ||
    lower.startsWith('in ')
  ) {
    return {
      label,
      icon: Sparkles,
      toneClass:
        'bg-[#2563EB]/[0.09] text-[#1D4ED8] dark:bg-[#60A5FA]/[0.16] dark:text-[#93C5FD]',
    };
  }
  if (sectionKey === 'top_picks' && isLeadHero) {
    return {
      label: 'Top Story',
      icon: Star,
      toneClass:
        'bg-[#7C3AED]/[0.09] text-[#6D28D9] dark:bg-[#A78BFA]/[0.16] dark:text-[#C4B5FD]',
    };
  }
  return null;
}

function ReasonBadge({
  card,
  sectionKey,
  isLeadHero = false,
}: {
  card: DiscoverCard;
  sectionKey: string;
  isLeadHero?: boolean;
}) {
  const badge = getReasonBadge(card, sectionKey, isLeadHero);
  if (!badge) return null;
  const Icon = badge.icon;
  return (
    <span
      className={[
        'inline-flex h-[22px] items-center gap-1 rounded-[5px] px-2 text-[11px] font-medium leading-[1.4]',
        badge.toneClass,
      ].join(' ')}
    >
      <Icon aria-hidden="true" className="h-3 w-3 shrink-0" />
      <span>{badge.label}</span>
    </span>
  );
}

function PublisherIdentity({
  card,
  size = 'sm',
}: {
  card: DiscoverCard;
  size?: 'sm' | 'md';
}) {
  const [iconFailed, setIconFailed] = useState(false);
  const label = compactSourceLabel(card);
  const iconUrl = !iconFailed
    ? sanitizeHttpUrl(card.publisher_icon_url) || sanitizeHttpUrl(card.publisher_logo_url)
    : null;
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
            'inline-flex shrink-0 items-center justify-center rounded-[4px] font-semibold select-none',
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
 * Editorial Discover Page (aligned with ReaderPod iOS `DiscoverView` &
 * `DiscoverAdaptiveLayoutPlanner`):
 * - Lead Wide Hero Feature (12-col editorial magazine split) at the top of `Top Stories`
 * - Full-width responsive 2/3/4-column magazine photo grid with unobstructed `16:10` cover photography
 * - Full-width responsive multi-column newspaper grid for coverless/fallback articles (ZERO empty right desert)
 * - iOS-parity tinted reason badges (`Top Story`, `Deep Read`, `5-Min Read`, `Fresh Pick`, etc.)
 * - ZERO Save / Share / External-Link buttons on Discover cards; clicking any card opens
 *   the full Reader preview where Save to Queue, Share, and Highlight belong.
 */
export function DiscoverPage() {
  const api = useApi();
  const navigate = useNavigate();
  const [sections, setSections] = useState<DiscoverSection[]>([]);
  const [failedCovers, setFailedCovers] = useState<Set<string>>(() => new Set());
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadDiscover = useCallback(
    async (isManualRefresh = false) => {
      if (isManualRefresh) {
        setRefreshing(true);
      } else {
        setLoading(true);
      }
      setError(null);
      try {
        const res = await api.getDiscoverFeed();
        setSections(res.sections || []);
        if (isManualRefresh) {
          setFailedCovers(new Set());
        }
      } catch (err) {
        setError(err instanceof Error ? err.message : 'Unable to load Discover.');
      } finally {
        setLoading(false);
        setRefreshing(false);
      }
    },
    [api],
  );

  useEffect(() => {
    void loadDiscover(false);
  }, [loadDiscover]);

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

  const discoverTopbar = (
    <>
      <div className="flex min-w-0 items-center gap-2">
        <Compass aria-hidden="true" className="h-4 w-4 shrink-0 text-[var(--text-secondary)]" />
        <h1 className="whitespace-nowrap text-[15px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]">
          Discover
        </h1>
      </div>

      <button
        type="button"
        onClick={() => void loadDiscover(true)}
        disabled={loading || refreshing}
        data-testid="discover-refresh-btn"
        className="inline-flex h-[30px] shrink-0 items-center gap-1.5 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-2.5 text-[12px] font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] transition-colors hover:bg-[var(--bg-subtle)] disabled:opacity-50"
      >
        <RefreshCw
          aria-hidden="true"
          className={['h-3.5 w-3.5', refreshing ? 'animate-spin' : ''].join(' ')}
        />
        <span>Refresh</span>
      </button>
    </>
  );

  return (
    <AppShell header={discoverTopbar}>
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

          {/* 3/4-col magazine grid skeleton */}
          <div className="grid grid-cols-1 gap-x-7 gap-y-10 md:grid-cols-2 xl:grid-cols-3 2xl:grid-cols-4">
            {[0, 1, 2, 3].map((idx) => (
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
        <div className="border-t border-[var(--border-hairline)] py-14 text-center">
          <p className="text-sm font-medium text-[var(--text-primary)]">{error}</p>
          <button
            type="button"
            onClick={() => void loadDiscover(true)}
            className="mt-4 inline-flex h-8 items-center gap-1.5 rounded-md border border-[var(--border-strong)] bg-[var(--bg-card)] px-3.5 text-xs font-medium text-[var(--text-primary)] shadow-[0_1px_2px_rgba(0,0,0,0.04)] hover:bg-[var(--bg-subtle)]"
          >
            <RefreshCw className="h-3.5 w-3.5" />
            <span>Try Again</span>
          </button>
        </div>
      ) : sections.length === 0 ? (
        <div className="border-t border-[var(--border-hairline)] py-16 text-center text-sm text-[var(--text-muted)]">
          No Discover recommendations available right now.
        </div>
      ) : (
        <div className="space-y-12" data-testid="discover-sections">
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
                <div className="mb-5 flex items-baseline justify-between gap-4">
                  <h2 className="text-[18px] font-bold tracking-[-0.02em] text-[var(--text-primary)]">
                    {section.title}
                  </h2>
                </div>

                {/* 1. Lead Wide Hero Feature (12-Column Editorial Magazine Split) */}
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
                          ? 'mb-9 border-b border-[var(--border-hairline)] pb-9'
                          : ''
                      }
                    >
                      <button
                        type="button"
                        onClick={() => openDiscoverCard(hero)}
                        data-testid={`discover-card-${heroKey}`}
                        className="group grid w-full grid-cols-1 items-center gap-6 text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)] focus-visible:ring-offset-4 focus-visible:ring-offset-[var(--bg-canvas)] lg:grid-cols-12 lg:gap-9"
                      >
                        <div className="overflow-hidden rounded-2xl bg-[var(--bg-subtle)] shadow-[var(--shadow-card)] ring-1 ring-inset ring-[var(--border-hairline)] lg:col-span-7">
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
                          <div className="flex flex-wrap items-center gap-2.5">
                            <PublisherIdentity card={hero} size="md" />
                            <ReasonBadge
                              card={hero}
                              sectionKey={section.section_key}
                              isLeadHero
                            />
                          </div>

                          <h3 className="mt-3.5 font-editorial text-[26px] font-bold leading-[1.18] tracking-[-0.02em] text-[var(--text-primary)] transition-colors group-hover:opacity-75 sm:text-[32px]">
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

                {/* 2. Full-Width Responsive Magazine Photo Grid (Unobstructed 16:10 Photography, Zero Orphan Tiles) */}
                {planned.visualGrid.length > 0 && (
                  <div
                    data-testid={`discover-visual-grid-${section.section_key}`}
                    className={[
                      'grid grid-cols-1 gap-x-6 gap-y-9 sm:grid-cols-2',
                      planned.visualGrid.length === 2
                        ? ''
                        : planned.visualGrid.length === 4
                          ? 'xl:grid-cols-4'
                          : 'xl:grid-cols-3 2xl:grid-cols-4',
                    ]
                      .filter(Boolean)
                      .join(' ')}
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
                            <div className="aspect-[16/10] w-full overflow-hidden rounded-xl bg-[var(--bg-subtle)] shadow-[var(--shadow-card)] ring-1 ring-inset ring-[var(--border-hairline)]">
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
                                <span className="shrink-0 text-[11.5px] tabular-nums text-[var(--text-muted)]">
                                  {card.reading_time_minutes} min
                                </span>
                              )}
                            </div>

                            <h3 className="mt-2 line-clamp-3 font-editorial text-[18px] font-semibold leading-[1.3] tracking-[-0.015em] text-[var(--text-primary)] transition-opacity group-hover:opacity-75">
                              {card.title}
                            </h3>

                            {summary && (
                              <p className="mt-1.5 line-clamp-2 text-[13.5px] leading-[1.55] text-[var(--text-secondary)]">
                                {summary}
                              </p>
                            )}

                            <div className="mt-2.5">
                              <ReasonBadge card={card} sectionKey={section.section_key} />
                            </div>
                          </button>
                        </article>
                      );
                    })}
                  </div>
                )}

                {/* 3. Full-Width Multi-Column Editorial Text Grid for Coverless Articles (Zero Blank Right Void) */}
                {planned.editorialText.length > 0 && (
                  <div
                    data-testid={`discover-text-rows-${section.section_key}`}
                    className={[
                      'grid grid-cols-1 gap-x-7 gap-y-0',
                      planned.editorialText.length === 2
                        ? 'sm:grid-cols-2'
                        : planned.editorialText.length >= 3
                          ? 'sm:grid-cols-2 xl:grid-cols-3'
                          : '',
                      planned.visualGrid.length > 0 ? 'mt-10' : '',
                    ]
                      .filter(Boolean)
                      .join(' ')}
                  >
                    {planned.editorialText.map((card) => {
                      const key = getDiscoverCardKey(card);
                      const summary = nonDuplicatedSummary(card.summary, card.title);
                      const author = primaryAuthorLabel(card);
                      const source = compactSourceLabel(card);
                      const showAuthor =
                        author && author.toLowerCase() !== source.toLowerCase();

                      return (
                        <article
                          key={key}
                          className="border-t border-[var(--border-hairline)] py-5"
                        >
                          <button
                            type="button"
                            onClick={() => openDiscoverCard(card)}
                            data-testid={`discover-card-${key}`}
                            className="group -mx-2.5 block w-[calc(100%+20px)] rounded-xl px-2.5 py-1.5 text-left transition-colors hover:bg-[var(--bg-hover)] focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--accent-link)]"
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

                            <h3 className="mt-2 font-editorial text-[19px] font-semibold leading-[1.3] tracking-[-0.015em] text-[var(--text-primary)] transition-opacity group-hover:opacity-75">
                              {card.title}
                            </h3>

                            {summary && (
                              <p className="mt-1.5 line-clamp-3 text-[13.5px] leading-[1.58] text-[var(--text-secondary)]">
                                {summary}
                              </p>
                            )}

                            <div className="mt-2.5">
                              <ReasonBadge card={card} sectionKey={section.section_key} />
                            </div>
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
