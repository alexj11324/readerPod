import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { SidebarProvider } from '../lib/sidebar';
import { ThemeProvider } from '../lib/theme';
import { ToastProvider } from '../lib/toast';
import { FeedsPage } from '../pages/FeedsPage';
import { SearchPage } from '../pages/SearchPage';
import { TagPill } from '../components/TagPill';
import type { FeedSubscription, LibraryItem } from '../types/api';

const mockGetToken = async () => 'test-token';
const mockSignOut = async () => {};
const mockAuthValue = {
  mode: 'local-dev' as const,
  isLoaded: true,
  isSignedIn: true,
  user: { id: 'u1', email: 'alex@getreaderpod.app', fullName: 'Alex Jiang', initials: 'AJ' },
  getToken: mockGetToken,
  signOut: mockSignOut,
};

vi.mock('../lib/auth', () => ({
  useReaderPodAuth: () => mockAuthValue,
  ReaderPodAccountMenu: () => <div data-testid="mock-account-menu">AJ</div>,
}));

function makeInboxItem(id: string, domain: string, title: string, tags: string[] = []): LibraryItem {
  return {
    id,
    article_id: `art-${id}`,
    state: 'inbox',
    queue_order: 1000,
    is_pinned: false,
    is_favorite: false,
    tags,
    note: '',
    progress_ratio: 0,
    is_completed: false,
    read_revision: 1,
    saved_via: 'rss',
    import_status: 'ready',
    saved_at: '2026-12-23T08:00:00Z',
    article: {
      id: `art-${id}`,
      source_type: 'web',
      canonical_url: `https://${domain}/${id}`,
      source_domain: domain,
      title,
      authors: ['Craig Mod'],
      published_at: '2026-12-22T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      word_count: 1800,
      content_version: 1,
    },
  };
}

function makeSub(id: string, title: string, domain: string, overrides: Partial<FeedSubscription> = {}): FeedSubscription {
  return {
    id,
    feed_url: `https://${domain}/feed.xml`,
    site_url: `https://${domain}`,
    title,
    status: 'active',
    poll_interval_minutes: 60,
    last_polled_at: new Date(Date.now() - 12 * 60_000).toISOString(),
    consecutive_failures: 0,
    ...overrides,
  };
}

function wrap(ui: React.ReactNode, initialPath = '/feeds') {
  return render(
    <ThemeProvider>
      <SidebarProvider>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialPath]}>
            <Routes>
              <Route path="/feeds" element={ui} />
              <Route path="/feeds/:subscriptionId" element={ui} />
              <Route path="/search" element={ui} />
              <Route path="*" element={ui} />
            </Routes>
          </MemoryRouter>
        </ToastProvider>
      </SidebarProvider>
    </ThemeProvider>,
  );
}

describe('FeedsPage, AddFeedModal, Full-Text Search & Signature TagPill', () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    localStorage.clear();
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.restoreAllMocks();
  });

  it('renders signature colored-dot TagPill without # prefix, with semantic tint, and safe descender line-height', () => {
    render(<TagPill tag="#typography" size="xs" data-testid="pill-design" />);
    const pill = screen.getByTestId('pill-design');
    expect(pill).toHaveTextContent('typography');
    expect(pill.textContent).not.toContain('#');
    expect(pill.querySelector('span.rounded-full')).not.toBeNull();
    expect(pill.className).toMatch(/text-\[#|bg-\[#/);
    // Guard against CSS `leading-none` + `truncate` (`overflow: hidden`) slicing descenders (g/p/y/q/j)
    expect(pill.className).not.toContain('leading-none');
    expect(pill.className).not.toContain('leading-tight');
  });

  it('supports Feeds Inbox triage (Move to Queue + inline TagPicker) and Following subscription management', async () => {
    const user = userEvent.setup();
    const inboxItem = makeInboxItem('in-1', 'craigmod.com', 'Walking Kii Peninsula', ['craft']);
    inboxItem.note = 'Personal triage note only shown in summary density';
    const sub1 = makeSub('sub-1', 'Craig Mod — Roden', 'craigmod.com');
    const sub2 = makeSub('sub-2', 'Stratechery', 'stratechery.com', {
      status: 'error',
      last_error_code: 'http_403',
      consecutive_failures: 2,
    });

    const patchCalls: Array<{ url: string; body: Record<string, unknown> }> = [];
    const deleteCalls: string[] = [];

    globalThis.fetch = vi.fn(async (input, init) => {
      const url = String(input);
      const method = (init?.method || 'GET').toUpperCase();

      if (url.includes('/v1/library/items/in-1') && method === 'PATCH') {
        const body = JSON.parse(String(init?.body || '{}')) as Record<string, unknown>;
        patchCalls.push({ url, body });
        return new Response(JSON.stringify({ ...inboxItem, ...body }), { status: 200 });
      }
      if (url.includes('/v1/library/items')) {
        return new Response(JSON.stringify({ items: [inboxItem], next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/feeds/subscriptions/sub-2') && method === 'DELETE') {
        deleteCalls.push(url);
        return new Response(null, { status: 204 });
      }
      if (url.includes('/v1/feeds/subscriptions')) {
        return new Response(
          JSON.stringify({ subscriptions: [sub1, sub2], subscription_limit: 50 }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/library/tags')) {
        return new Response(
          JSON.stringify({ tags: [{ name: 'craft', count: 3 }, { name: 'design', count: 2 }] }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    wrap(<FeedsPage />, '/feeds');

    await waitFor(() => {
      expect(screen.getByTestId('article-row-in-1')).toBeInTheDocument();
    });

    // Uniform compact 2-line default: note excerpt is hidden until user explicitly switches to Summary density
    expect(screen.queryByText('Personal triage note only shown in summary density')).not.toBeInTheDocument();
    await user.click(screen.getByTestId('feeds-density-summary'));
    expect(screen.getByText('Personal triage note only shown in summary density')).toBeInTheDocument();
    await user.click(screen.getByTestId('feeds-density-compact'));
    expect(screen.queryByText('Personal triage note only shown in summary density')).not.toBeInTheDocument();

    // Workspace main container stays flush-aligned (never centered mx-auto detached from topbar)
    const mainEl = document.querySelector('main');
    expect(mainEl).not.toBeNull();
    expect(mainEl!.className).not.toContain('mx-auto');

    // Inline tag picker portals directly to document.body (outside row stacking contexts) and attaches a new tag cleanly
    await user.click(screen.getByTestId('row-edit-tags-in-1'));
    const tagPopover = screen.getByTestId('tag-picker-popover');
    expect(tagPopover).toBeInTheDocument();
    expect(tagPopover.parentElement).toBe(document.body);
    expect(screen.getByTestId('article-row-in-1')).not.toContainElement(tagPopover);

    // Tag pill stays outside the hover-hidden container (never hidden or covered on row hover)
    const craftPill = screen.getByTestId('article-row-in-1').querySelector('button[class*="rounded-[5px]"]');
    expect(craftPill).not.toBeNull();
    expect(craftPill!.closest('[class*="group-hover:opacity-0"]')).toBeNull();

    await user.click(screen.getByTestId('tag-picker-option-design'));
    await waitFor(() => {
      expect(patchCalls.some((c) => Array.isArray(c.body.tags) && c.body.tags.includes('design'))).toBe(true);
    });

    // One-click Save to Queue moves inbox item out of Feeds into Queue
    await user.click(screen.getByTestId('row-save-to-queue-in-1'));
    await waitFor(() => {
      expect(patchCalls.some((c) => c.body.state === 'queue')).toBe(true);
      expect(screen.queryByTestId('article-row-in-1')).not.toBeInTheDocument();
    });

    // Switch to Following tab -> quota pill, error state, and Unfollow action
    await user.click(screen.getByTestId('feeds-tab-following'));
    await waitFor(() => {
      expect(screen.getByTestId('feeds-following-view')).toBeInTheDocument();
      expect(screen.getByTestId('feeds-quota-pill')).toHaveTextContent('2 / 50 feeds');
      expect(screen.getByTestId('subscription-row-sub-2')).toHaveTextContent(/Couldn’t refresh/i);
      expect(screen.getByTestId('subscription-row-sub-2')).not.toHaveTextContent(/http_403/i);
    });

    await user.click(screen.getByTestId('unsubscribe-btn-sub-2'));
    await waitFor(() => {
      expect(deleteCalls.length).toBe(1);
      expect(screen.queryByTestId('subscription-row-sub-2')).not.toBeInTheDocument();
    });
  });

  it('resolves feeds and follows from AddFeedModal including 402 plan limit callout', async () => {
    const user = userEvent.setup();
    const sub1 = makeSub('sub-1', 'Craig Mod', 'craigmod.com');

    globalThis.fetch = vi.fn(async (input, init) => {
      const url = String(input);
      const method = (init?.method || 'GET').toUpperCase();
      if (url.includes('/v1/library/items')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/feeds/directory')) {
        return new Response(
          JSON.stringify({
            contract_version: 1,
            available_categories: ['popular', 'design'],
            items: [
              {
                id: 'dir-1',
                title: 'Works in Progress',
                subtitle: 'Notes on progress and science',
                feed_url: 'https://worksinprogress.co/feed/',
                site_url: 'https://worksinprogress.co',
                site_domain: 'worksinprogress.co',
                language: 'en',
                categories: ['popular'],
                source_kind: 'feed',
                transport: 'direct_rss',
                recent_posts_7d: 2,
              },
            ],
            writers: [],
            generated_at: '2026-12-23T00:00:00Z',
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/feeds/resolve') && method === 'POST') {
        return new Response(
          JSON.stringify({
            contract_version: 1,
            query_kind: 'keyword',
            candidates: [
              {
                id: 'cand-1',
                title: 'Daring Fireball',
                subtitle: 'daringfireball.net',
                feed_url: 'https://daringfireball.net/feeds/main',
                site_url: 'https://daringfireball.net',
                site_domain: 'daringfireball.net',
                categories: ['ai-tech'],
                source_kind: 'feed',
                transport: 'direct_rss',
                discovered_via: 'directory_live',
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/feeds/subscriptions') && method === 'POST') {
        return new Response(
          JSON.stringify({
            code: 'feed_subscription_limit_exceeded',
            message: 'Free plan supports up to 10 feeds.',
            tier: 'free',
            current_count: 10,
            limit: 10,
          }),
          { status: 402 },
        );
      }
      if (url.includes('/v1/feeds/subscriptions')) {
        return new Response(
          JSON.stringify({ subscriptions: [sub1], subscription_limit: 10 }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ items: [], tags: [] }), { status: 200 });
    });

    wrap(<FeedsPage />, '/feeds');
    await waitFor(() => expect(screen.getByTestId('feeds-add-btn')).toBeInTheDocument());

    await user.click(screen.getByTestId('feeds-add-btn'));
    expect(screen.getByTestId('add-feed-modal')).toBeInTheDocument();
    await waitFor(() => {
      expect(screen.getByTestId('directory-feed-dir-1')).toHaveTextContent('Works in Progress');
    });

    await user.type(screen.getByTestId('add-feed-input'), 'Daring Fireball');
    await user.click(screen.getByTestId('add-feed-submit-btn'));
    await waitFor(() => {
      expect(screen.getByTestId('resolve-candidate-cand-1')).toHaveTextContent('Daring Fireball');
    });

    await user.click(screen.getByRole('button', { name: 'Follow' }));
    await waitFor(() => {
      expect(screen.getByTestId('feed-limit-alert')).toHaveTextContent('Free plan supports up to 10 feeds.');
    });
  });

  it('wires SearchPage to real GET /v1/sync/search full-text endpoint with scope & state filters', async () => {
    const user = userEvent.setup();
    const searchUrls: string[] = [];

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/sync/search')) {
        searchUrls.push(url);
        return new Response(
          JSON.stringify({
            query: 'typography',
            total: 2,
            hits: [
              {
                hit_type: 'article',
                library_item_id: 'item-1',
                article_id: 'art-1',
                title: 'Editorial Typography on Warm Paper',
                authors: ['Matthew Butterick'],
                state: 'queue',
                snippet: 'Great typography disappears into comfortable long-form reading.',
                score: 0.94,
              },
              {
                hit_type: 'highlight',
                library_item_id: 'item-1',
                article_id: 'art-1',
                locator_id: 'blk_3',
                title: 'Editorial Typography on Warm Paper',
                authors: ['Matthew Butterick'],
                state: 'queue',
                snippet: 'Typography is what language looks like.',
                score: 0.89,
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/library/items')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/library/tags')) {
        return new Response(JSON.stringify({ tags: [] }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    wrap(<SearchPage />, '/search');

    const input = screen.getByTestId('search-library-input');
    await user.type(input, 'typography');

    await waitFor(() => {
      expect(screen.getByTestId('search-hit-item-1-0')).toHaveTextContent(
        'Editorial Typography on Warm Paper',
      );
      expect(screen.getByTestId('search-hit-item-1-1')).toHaveTextContent('Highlight');
    });

    await user.click(screen.getByTestId('search-facet-highlights'));
    await user.click(screen.getByTestId('search-state-queue'));

    await waitFor(() => {
      expect(
        searchUrls.some(
          (u) => u.includes('q=typography') && u.includes('scope=highlights') && u.includes('state=queue'),
        ),
      ).toBe(true);
    });
  });

  it('renders Django NewsletterAliasSchema address/status fields and handles disabled aliases cleanly', async () => {
    const user = userEvent.setup();
    let aliasStatus: 'active' | 'disabled' = 'active';

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/extended/newsletters/alias')) {
        return new Response(
          JSON.stringify({
            id: 'alias-1',
            address: 'reader.123@news.getreaderpod.app',
            status: aliasStatus,
            blocked_senders: [],
            forward_confirmations: true,
            created_at: '2026-12-20T00:00:00Z',
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/feeds/directory')) {
        return new Response(JSON.stringify({ items: [], total: 0 }), { status: 200 });
      }
      if (url.includes('/v1/feeds/subscriptions')) {
        return new Response(JSON.stringify({ subscriptions: [], subscription_limit: 10 }), {
          status: 200,
        });
      }
      return new Response(JSON.stringify({ items: [], tags: [] }), { status: 200 });
    });

    const { unmount } = wrap(<FeedsPage />, '/feeds');
    await waitFor(() => expect(screen.getByTestId('feeds-add-btn')).toBeInTheDocument());

    await user.click(screen.getByTestId('feeds-add-btn'));
    await user.click(screen.getByRole('tab', { name: 'Newsletter' }));
    await waitFor(() => {
      expect(screen.getByTestId('newsletter-alias-email')).toHaveTextContent(
        'reader.123@news.getreaderpod.app',
      );
    });
    unmount();

    aliasStatus = 'disabled';
    wrap(<FeedsPage />, '/feeds');
    await waitFor(() => expect(screen.getByTestId('feeds-add-btn')).toBeInTheDocument());
    await user.click(screen.getByTestId('feeds-add-btn'));
    await user.click(screen.getByRole('tab', { name: 'Newsletter' }));
    await waitFor(() => {
      expect(screen.getByTestId('newsletter-alias-disabled')).toBeInTheDocument();
      expect(screen.queryByTestId('newsletter-alias-email')).not.toBeInTheDocument();
    });
  });

  it('sanitizes untrusted external URLs in FeedsPage detail header and issue rows against javascript:/data: schemes', async () => {
    const unsafeSub = makeSub('sub-unsafe', 'Untrusted Feed', 'untrusted.example', {
      site_url: 'javascript:alert(1)',
    });

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/feeds/subscriptions/sub-unsafe/articles')) {
        return new Response(
          JSON.stringify({
            subscription_id: 'sub-unsafe',
            feed_title: 'Untrusted Feed',
            source_domain: 'untrusted.example',
            articles: [
              {
                article: {
                  id: 'art-xss',
                  source_type: 'web',
                  canonical_url: 'javascript:alert(2)',
                  source_domain: 'untrusted.example',
                  title: 'Malicious Script Link',
                  authors: ['Eve'],
                  published_at: '2026-12-21T00:00:00Z',
                  detected_language: 'en',
                  access_state: 'public_full',
                  word_count: 500,
                  content_version: 1,
                },
                discovered_at: '2026-12-21T00:00:00Z',
                published_at: '2026-12-21T00:00:00Z',
                library_item_id: null,
                state: null,
                is_completed: false,
              },
              {
                article: {
                  id: 'art-data',
                  source_type: 'web',
                  canonical_url: 'data:text/html,<script>alert(3)</script>',
                  source_domain: 'untrusted.example',
                  title: 'Data URI Issue',
                  authors: ['Eve'],
                  published_at: '2026-12-21T00:00:00Z',
                  detected_language: 'en',
                  access_state: 'public_full',
                  word_count: 500,
                  content_version: 1,
                },
                discovered_at: '2026-12-21T00:00:00Z',
                published_at: '2026-12-21T00:00:00Z',
                library_item_id: null,
                state: null,
                is_completed: false,
              },
            ],
            next_cursor: null,
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/feeds/subscriptions')) {
        return new Response(
          JSON.stringify({ subscriptions: [unsafeSub], subscription_limit: 10 }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ items: [], tags: [] }), { status: 200 });
    });

    wrap(<FeedsPage />, '/feeds/sub-unsafe');

    await waitFor(() => {
      expect(screen.getByTestId('feed-article-art-xss')).toHaveTextContent('Malicious Script Link');
      expect(screen.getByTestId('feed-article-art-data')).toHaveTextContent('Data URI Issue');
    });

    // Header site_url fell back safely to https://untrusted.example (never javascript:)
    const allAnchors = Array.from(document.querySelectorAll('a'));
    for (const anchor of allAnchors) {
      const href = anchor.getAttribute('href') || '';
      expect(href).not.toMatch(/^\s*(?:javascript|data|vbscript):/i);
    }
    // Malicious article rows render title as non-link text, not <a>
    expect(screen.getByTestId('feed-article-art-xss').querySelector('a')).toBeNull();
    expect(screen.getByTestId('feed-article-art-data').querySelector('a')).toBeNull();
  });
});
