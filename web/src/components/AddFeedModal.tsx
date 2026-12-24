import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  Check,
  Copy,
  Globe,
  Loader2,
  Mail,
  Plus,
  Rss,
  Search,
  Sparkles,
  X,
} from 'lucide-react';
import { ApiError } from '../lib/api';
import { isBillingOriginAvailable } from '../lib/billingOrigin';
import { getDomainMonogram, getDomainMonogramStyle } from '../lib/format';
import { SegmentedTabs } from './SegmentedTabs';
import { useApi } from '../lib/useApi';
import { useToast } from '../lib/toast';
import type {
  FeedDirectoryItem,
  FeedResolveCandidate,
  FeedSubscription,
  NewsletterAlias,
} from '../types/api';

interface AddFeedModalProps {
  open: boolean;
  existingSubscriptions: FeedSubscription[];
  subscriptionLimit?: number | null;
  onClose: () => void;
  onSubscribed: (sub: FeedSubscription) => void;
}

const CATEGORY_LABELS: Record<string, string> = {
  all: 'All',
  popular: 'Popular',
  writers: 'Writers',
  'ai-tech': 'AI & Tech',
  engineering: 'Engineering',
  design: 'Design',
  science: 'Science',
  finance: 'Finance',
  news: 'News',
  culture: 'Culture',
  podcasts: 'Podcasts',
};

function formatCategoryLabel(slug: string): string {
  return (
    CATEGORY_LABELS[slug] ||
    slug
      .split('-')
      .map((part) => (part ? part[0].toUpperCase() + part.slice(1) : ''))
      .join(' ')
  );
}

function normalizeFeedKey(url: string): string {
  return url.trim().toLowerCase().replace(/\/+$/, '');
}

function looksLikeDirectUrl(value: string): boolean {
  const trimmed = value.trim();
  return /^https?:\/\//i.test(trimmed) || /^rsshub:\/\//i.test(trimmed);
}

export function AddFeedModal({
  open,
  existingSubscriptions,
  subscriptionLimit,
  onClose,
  onSubscribed,
}: AddFeedModalProps) {
  const api = useApi();
  const { showToast } = useToast();
  const inputRef = useRef<HTMLInputElement>(null);

  const [activeTab, setActiveTab] = useState<'feeds' | 'newsletter'>('feeds');
  const [query, setQuery] = useState('');
  const [resolving, setResolving] = useState(false);
  const [resolveError, setResolveError] = useState<string | null>(null);
  const [candidates, setCandidates] = useState<FeedResolveCandidate[] | null>(null);

  const [directoryItems, setDirectoryItems] = useState<FeedDirectoryItem[]>([]);
  const [directoryCategories, setDirectoryCategories] = useState<string[]>([]);
  const [selectedCategory, setSelectedCategory] = useState<string>('all');
  const [loadingDirectory, setLoadingDirectory] = useState(false);

  const [subscribingUrl, setSubscribingUrl] = useState<string | null>(null);
  const [limitError, setLimitError] = useState<{
    message: string;
    currentCount?: number;
    limit?: number;
  } | null>(null);

  const [newsletterAlias, setNewsletterAlias] = useState<NewsletterAlias | null>(null);
  const [loadingAlias, setLoadingAlias] = useState(false);
  const [aliasError, setAliasError] = useState<string | null>(null);
  const [copiedAlias, setCopiedAlias] = useState(false);

  const subscribedKeys = useMemo(() => {
    const set = new Set<string>();
    for (const sub of existingSubscriptions) {
      set.add(normalizeFeedKey(sub.feed_url));
    }
    return set;
  }, [existingSubscriptions]);

  useEffect(() => {
    if (!open) return;
    setResolveError(null);
    setLimitError(null);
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

  useEffect(() => {
    if (!open || activeTab !== 'feeds') return;
    let active = true;
    setLoadingDirectory(true);
    api
      .getFeedDirectory({
        category: selectedCategory === 'all' ? undefined : selectedCategory,
        limit: 24,
      })
      .then((res) => {
        if (!active) return;
        setDirectoryItems(res.items || []);
        if (selectedCategory === 'all' && Array.isArray(res.available_categories)) {
          setDirectoryCategories(res.available_categories.slice(0, 8));
        }
      })
      .catch(() => {
        if (!active) return;
        setDirectoryItems([]);
      })
      .finally(() => {
        if (active) setLoadingDirectory(false);
      });
    return () => {
      active = false;
    };
  }, [api, open, activeTab, selectedCategory]);

  useEffect(() => {
    if (!open || activeTab !== 'newsletter' || newsletterAlias) return;
    let active = true;
    setLoadingAlias(true);
    setAliasError(null);
    api
      .getNewsletterAlias()
      .then((alias) => {
        if (active) setNewsletterAlias(alias);
      })
      .catch(() => {
        if (active) {
          setAliasError('Newsletter forwarding address is currently unavailable.');
        }
      })
      .finally(() => {
        if (active) setLoadingAlias(false);
      });
    return () => {
      active = false;
    };
  }, [api, open, activeTab, newsletterAlias]);

  if (!open) return null;

  async function handleFollow(feedUrl: string) {
    const cleaned = feedUrl.trim();
    if (!cleaned) return;
    setSubscribingUrl(cleaned);
    setResolveError(null);
    setLimitError(null);
    try {
      const sub = await api.subscribeFeed(cleaned);
      onSubscribed(sub);
      showToast(`Following ${sub.title}`);
    } catch (err) {
      if (err instanceof ApiError && err.status === 402) {
        setLimitError({
          message: err.message,
          currentCount:
            typeof err.details?.current_count === 'number'
              ? err.details.current_count
              : undefined,
          limit: typeof err.details?.limit === 'number' ? err.details.limit : undefined,
        });
      } else {
        setResolveError(err instanceof Error ? err.message : 'Unable to follow this feed.');
      }
    } finally {
      setSubscribingUrl(null);
    }
  }

  async function handleLookupSubmit(e: React.FormEvent) {
    e.preventDefault();
    const cleaned = query.trim();
    if (!cleaned) {
      setCandidates(null);
      setResolveError(null);
      return;
    }

    setResolving(true);
    setResolveError(null);
    setLimitError(null);

    try {
      const res = await api.resolveFeed(cleaned);
      const found = Array.isArray(res?.candidates) ? res.candidates : [];
      if (found.length > 0) {
        setCandidates(found);
      } else if (looksLikeDirectUrl(cleaned)) {
        // Fallback: let backend validate and subscribe directly to the entered feed URL
        setCandidates(null);
        await handleFollow(cleaned);
      } else {
        setCandidates([]);
        setResolveError(
          `No publications matched “${cleaned}”. Try pasting the website link directly.`,
        );
      }
    } catch {
      if (looksLikeDirectUrl(cleaned)) {
        setCandidates(null);
        await handleFollow(cleaned);
      } else {
        setCandidates([]);
        setResolveError('Could not look up publications right now. Try pasting a website link.');
      }
    } finally {
      setResolving(false);
    }
  }

  async function handleCopyAlias() {
    if (!newsletterAlias?.address || newsletterAlias.status === 'disabled') return;
    try {
      await navigator.clipboard.writeText(newsletterAlias.address);
      setCopiedAlias(true);
      showToast('Newsletter email copied');
      window.setTimeout(() => setCopiedAlias(false), 1800);
    } catch {
      showToast('Copy failed');
    }
  }

  const showCandidates = candidates !== null && query.trim().length > 0;

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-labelledby="add-feed-modal-title"
      data-testid="add-feed-modal"
      className="fixed inset-0 z-50 flex items-center justify-center p-4"
    >
      <div
        className="fixed inset-0 bg-[#1A1612]/40 backdrop-blur-[2px]"
        onClick={onClose}
      />
      <div className="rp-card relative z-10 flex max-h-[84vh] w-full max-w-[560px] flex-col overflow-hidden shadow-[var(--shadow-popover)]">
        {/* Header: stacks tabs cleanly below title on <640px mobile */}
        <div className="flex flex-col gap-3 border-b border-[var(--border-hairline)] px-5 py-4 sm:flex-row sm:items-center sm:justify-between">
          <div className="flex items-center justify-between gap-2.5">
            <div className="flex items-center gap-2.5">
              <span className="flex h-8 w-8 shrink-0 items-center justify-center rounded-xl bg-[var(--accent-brand-soft)] text-[var(--accent-link)]">
                <Rss className="h-4 w-4" />
              </span>
              <div className="min-w-0">
                <h2
                  id="add-feed-modal-title"
                  className="whitespace-nowrap text-[15.5px] font-semibold tracking-[-0.015em] text-[var(--text-primary)]"
                >
                  Add a source
                </h2>
                {typeof subscriptionLimit === 'number' && (
                  <p className="whitespace-nowrap text-[11.5px] tabular-nums text-[var(--text-muted)]">
                    {existingSubscriptions.length} of {subscriptionLimit} feeds followed
                  </p>
                )}
              </div>
            </div>

            <button
              type="button"
              onClick={onClose}
              aria-label="Close add source dialog"
              className="rounded-full p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] sm:hidden"
            >
              <X className="h-4 w-4" />
            </button>
          </div>

          <div className="flex items-center justify-between gap-2 sm:justify-end">
            <SegmentedTabs<'feeds' | 'newsletter'>
              ariaLabel="Source type"
              size="sm"
              value={activeTab}
              onChange={setActiveTab}
              items={[
                { id: 'feeds', label: 'Publications' },
                { id: 'newsletter', label: 'Newsletter' },
              ]}
            />

            <button
              type="button"
              onClick={onClose}
              aria-label="Close add source dialog"
              className="hidden rounded-full p-1.5 text-[var(--text-muted)] transition-colors hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)] sm:inline-flex"
            >
              <X className="h-4 w-4" />
            </button>
          </div>
        </div>

        {activeTab === 'feeds' ? (
          <div className="flex min-h-0 flex-1 flex-col">
            {/* Smart URL / Keyword Resolver Bar */}
            <form
              onSubmit={handleLookupSubmit}
              className="border-b border-[var(--border-hairline)] px-5 py-3.5"
            >
              <div className="flex items-center gap-2">
                <div className="relative flex-1">
                  <Search className="pointer-events-none absolute left-3.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-[var(--text-faint)]" />
                  <input
                    ref={inputRef}
                    type="text"
                    value={query}
                    onChange={(e) => {
                      setQuery(e.target.value);
                      if (!e.target.value.trim()) {
                        setCandidates(null);
                        setResolveError(null);
                      }
                    }}
                    placeholder="Search or paste URL…"
                    aria-label="Feed URL or publication name"
                    data-testid="add-feed-input"
                    className={[
                      'h-10 w-full rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)] pl-9 text-[13.5px] text-[var(--text-primary)] placeholder:text-[var(--text-faint)] transition-colors focus:border-[var(--accent-brand)] focus:bg-[var(--bg-card)] focus:outline-none focus:ring-2 focus:ring-[var(--accent-brand-soft)] sm:text-sm',
                      query ? 'pr-8' : 'pr-3',
                    ].join(' ')}
                  />
                  {query && (
                    <button
                      type="button"
                      onClick={() => {
                        setQuery('');
                        setCandidates(null);
                        setResolveError(null);
                      }}
                      aria-label="Clear feed search"
                      className="absolute right-2.5 top-1/2 -translate-y-1/2 rounded-full p-0.5 text-[var(--text-muted)] hover:text-[var(--text-primary)]"
                    >
                      <X className="h-3.5 w-3.5" />
                    </button>
                  )}
                </div>

                <button
                  type="submit"
                  disabled={resolving || !query.trim()}
                  data-testid="add-feed-submit-btn"
                  className="inline-flex h-10 shrink-0 items-center gap-1.5 rounded-xl bg-[var(--accent-brand)] px-3 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)] disabled:opacity-45 sm:px-4"
                >
                  {resolving ? (
                    <Loader2 className="h-3.5 w-3.5 animate-spin" />
                  ) : looksLikeDirectUrl(query) ? (
                    <Plus className="h-3.5 w-3.5 stroke-[2.5]" />
                  ) : (
                    <Search className="h-3.5 w-3.5" />
                  )}
                  <span>{looksLikeDirectUrl(query) ? 'Find & Follow' : 'Find Feeds'}</span>
                </button>
              </div>

              {resolveError && (
                <p
                  role="alert"
                  className="mt-2.5 text-xs font-medium text-[var(--status-danger-fg)]"
                >
                  {resolveError}
                </p>
              )}

              {limitError && (
                <div
                  role="alert"
                  data-testid="feed-limit-alert"
                  className="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[var(--status-warning-border)] bg-[var(--status-warning-bg)] px-3.5 py-2.5 text-xs text-[var(--status-warning-fg)]"
                >
                  <span>
                    {limitError.message ||
                      `You’ve reached your plan limit (${limitError.currentCount ?? existingSubscriptions.length}/${limitError.limit ?? subscriptionLimit ?? ''} feeds).`}
                  </span>
                  {isBillingOriginAvailable() && (
                    <Link
                      to="/membership"
                      onClick={onClose}
                      className="inline-flex items-center gap-1 font-semibold text-[var(--accent-link)] hover:underline"
                    >
                      <Sparkles className="h-3 w-3" />
                      Upgrade plan
                    </Link>
                  )}
                </div>
              )}
            </form>

            {/* Body: Resolved Candidates OR Curated Directory */}
            <div className="min-h-0 flex-1 overflow-y-auto px-5 py-4">
              {showCandidates ? (
                <div className="space-y-3">
                  <div className="flex items-center justify-between">
                    <h3 className="text-[11px] font-semibold uppercase tracking-[0.06em] text-[var(--text-faint)]">
                      Discovered Feeds ({candidates.length})
                    </h3>
                    {looksLikeDirectUrl(query) && (
                      <button
                        type="button"
                        onClick={() => void handleFollow(query)}
                        disabled={subscribingUrl === query.trim()}
                        className="text-xs font-semibold text-[var(--accent-link)] hover:underline"
                      >
                        Follow this link directly
                      </button>
                    )}
                  </div>

                  {candidates.length === 0 ? (
                    <p className="py-8 text-center text-xs text-[var(--text-muted)]">
                      No feed candidates found for this query.
                    </p>
                  ) : (
                    <div className="divide-y divide-[var(--border-hairline)] rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)]/55">
                      {candidates.map((cand) => {
                        const followed = subscribedKeys.has(normalizeFeedKey(cand.feed_url));
                        const busy = subscribingUrl === cand.feed_url;
                        return (
                          <div
                            key={cand.id}
                            data-testid={`resolve-candidate-${cand.id}`}
                            className="flex items-center justify-between gap-3 px-3.5 py-3"
                          >
                            <div className="flex min-w-0 items-center gap-3">
                              <span
                                aria-hidden="true"
                                className={[
                                  'flex h-8 w-8 shrink-0 items-center justify-center rounded-lg text-xs font-semibold',
                                  getDomainMonogramStyle(cand.site_domain || cand.title),
                                ].join(' ')}
                              >
                                {getDomainMonogram(cand.site_domain, cand.title)}
                              </span>
                              <div className="min-w-0">
                                <div className="truncate text-[13.5px] font-semibold text-[var(--text-primary)]">
                                  {cand.title}
                                </div>
                                <div className="truncate text-[11.5px] text-[var(--text-muted)]">
                                  {cand.site_domain || cand.subtitle || cand.feed_url}
                                </div>
                              </div>
                            </div>

                            <button
                              type="button"
                              disabled={followed || busy}
                              onClick={() => void handleFollow(cand.feed_url)}
                              className={[
                                'inline-flex h-8 shrink-0 items-center gap-1.5 rounded-full px-3.5 text-xs font-semibold transition-colors',
                                followed
                                  ? 'bg-[var(--status-success-bg)] text-[var(--status-success-fg)]'
                                  : 'bg-[var(--accent-brand)] text-[var(--accent-brand-fg)] hover:bg-[var(--accent-brand-hover)] disabled:opacity-50',
                              ].join(' ')}
                            >
                              {busy ? (
                                <Loader2 className="h-3 w-3 animate-spin" />
                              ) : followed ? (
                                <Check className="h-3 w-3 stroke-[2.5]" />
                              ) : (
                                <Plus className="h-3 w-3 stroke-[2.5]" />
                              )}
                              <span>{followed ? 'Following' : 'Follow'}</span>
                            </button>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </div>
              ) : (
                <div className="space-y-3.5">
                  {/* Category Filter Pills */}
                  {directoryCategories.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5">
                      {['all', ...directoryCategories].map((slug) => {
                        const active = selectedCategory === slug;
                        return (
                          <button
                            key={slug}
                            type="button"
                            onClick={() => setSelectedCategory(slug)}
                            className={[
                              'rounded-full px-2.5 py-1 text-[11.5px] font-medium transition-colors',
                              active
                                ? 'bg-[var(--accent-brand-soft)] text-[var(--accent-link)] ring-1 ring-[var(--accent-brand-border)]'
                                : 'bg-[var(--bg-subtle)] text-[var(--text-secondary)] hover:bg-[var(--bg-control)] hover:text-[var(--text-primary)]',
                            ].join(' ')}
                          >
                            {formatCategoryLabel(slug)}
                          </button>
                        );
                      })}
                    </div>
                  )}

                  {loadingDirectory ? (
                    <div className="space-y-2.5 py-2">
                      {[0, 1, 2, 3].map((idx) => (
                        <div
                          key={idx}
                          className="h-14 animate-pulse rounded-xl bg-[var(--bg-subtle)]"
                        />
                      ))}
                    </div>
                  ) : directoryItems.length === 0 ? (
                    <div className="rounded-2xl border border-dashed border-[var(--border-strong)] px-5 py-8 text-center">
                      <Globe className="mx-auto h-5 w-5 text-[var(--text-faint)]" />
                      <p className="mt-2 text-xs font-medium text-[var(--text-secondary)]">
                        Paste any blog, writer, or website link above to follow it.
                      </p>
                    </div>
                  ) : (
                    <div className="divide-y divide-[var(--border-hairline)] rounded-2xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)]/45">
                      {directoryItems.map((item) => {
                        const followed = subscribedKeys.has(normalizeFeedKey(item.feed_url));
                        const busy = subscribingUrl === item.feed_url;
                        return (
                          <div
                            key={item.id}
                            data-testid={`directory-feed-${item.id}`}
                            className="flex items-center justify-between gap-3 px-3.5 py-3 transition-colors first:rounded-t-2xl last:rounded-b-2xl hover:bg-[var(--bg-hover)]"
                          >
                            <div className="flex min-w-0 items-center gap-3">
                              <span
                                aria-hidden="true"
                                className={[
                                  'flex h-8 w-8 shrink-0 items-center justify-center rounded-lg text-xs font-semibold',
                                  getDomainMonogramStyle(item.site_domain || item.title),
                                ].join(' ')}
                              >
                                {getDomainMonogram(item.site_domain, item.title)}
                              </span>
                              <div className="min-w-0">
                                <div className="truncate text-[13.5px] font-semibold text-[var(--text-primary)]">
                                  {item.title}
                                </div>
                                <div className="flex items-center gap-1.5 text-[11.5px] text-[var(--text-muted)]">
                                  <span className="truncate">{item.site_domain}</span>
                                  {typeof item.recent_posts_7d === 'number' &&
                                    item.recent_posts_7d > 0 && (
                                      <>
                                        <span aria-hidden="true">·</span>
                                        <span className="shrink-0 tabular-nums">
                                          {item.recent_posts_7d}/wk
                                        </span>
                                      </>
                                    )}
                                </div>
                              </div>
                            </div>

                            <button
                              type="button"
                              disabled={followed || busy}
                              onClick={() => void handleFollow(item.feed_url)}
                              className={[
                                'inline-flex h-7 shrink-0 items-center gap-1 rounded-full px-3 text-xs font-semibold transition-colors',
                                followed
                                  ? 'bg-[var(--status-success-bg)] text-[var(--status-success-fg)]'
                                  : 'border border-[var(--border-strong)] bg-[var(--bg-card)] text-[var(--text-primary)] hover:border-[var(--accent-brand)] hover:bg-[var(--accent-brand)] hover:text-[var(--accent-brand-fg)] disabled:opacity-50',
                              ].join(' ')}
                            >
                              {busy ? (
                                <Loader2 className="h-3 w-3 animate-spin" />
                              ) : followed ? (
                                <Check className="h-3 w-3 stroke-[2.5]" />
                              ) : (
                                <Plus className="h-3 w-3 stroke-[2.5]" />
                              )}
                              <span>{followed ? 'Following' : 'Follow'}</span>
                            </button>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </div>
              )}
            </div>
          </div>
        ) : (
          /* Newsletter Forwarding Tab */
          <div className="space-y-4 px-5 py-5">
            <div className="flex items-start gap-3">
              <span className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-[var(--accent-brand-soft)] text-[var(--accent-link)]">
                <Mail className="h-4 w-4" />
              </span>
              <div>
                <h3 className="text-sm font-semibold text-[var(--text-primary)]">
                  Subscribe to email newsletters cleanly
                </h3>
                <p className="mt-1 text-xs leading-relaxed text-[var(--text-secondary)]">
                  Use your private ReaderPod forwarding address when signing up for newsletters.
                  New issues arrive straight in your Feeds inbox without cluttering your email.
                </p>
              </div>
            </div>

            {loadingAlias ? (
              <div className="h-12 animate-pulse rounded-xl bg-[var(--bg-subtle)]" />
            ) : newsletterAlias?.status === 'disabled' ? (
              <p
                data-testid="newsletter-alias-disabled"
                className="rounded-xl bg-[var(--bg-subtle)] px-4 py-3 text-xs text-[var(--text-muted)]"
              >
                Your newsletter forwarding address is currently disabled.
              </p>
            ) : newsletterAlias?.address ? (
              <div className="flex items-center justify-between gap-2 rounded-xl border border-[var(--border-hairline)] bg-[var(--bg-canvas)] px-3.5 py-2.5">
                <code
                  data-testid="newsletter-alias-email"
                  className="font-code truncate text-xs font-medium text-[var(--text-primary)]"
                >
                  {newsletterAlias.address}
                </code>
                <button
                  type="button"
                  onClick={() => void handleCopyAlias()}
                  className="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-[var(--accent-brand)] px-3 py-1.5 text-xs font-semibold text-[var(--accent-brand-fg)] transition-colors hover:bg-[var(--accent-brand-hover)]"
                >
                  {copiedAlias ? (
                    <>
                      <Check className="h-3.5 w-3.5" />
                      Copied
                    </>
                  ) : (
                    <>
                      <Copy className="h-3.5 w-3.5" />
                      Copy
                    </>
                  )}
                </button>
              </div>
            ) : (
              <p className="rounded-xl bg-[var(--bg-subtle)] px-4 py-3 text-xs text-[var(--text-muted)]">
                {aliasError || 'No newsletter address available for this account yet.'}
              </p>
            )}
          </div>
        )}
      </div>
    </div>
  );
}
