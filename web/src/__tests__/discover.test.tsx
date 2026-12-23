import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { DiscoverPage } from '../pages/DiscoverPage';
import { ReaderPage } from '../pages/ReaderPage';
import { SidebarProvider } from '../lib/sidebar';
import { ThemeProvider } from '../lib/theme';
import { ToastProvider } from '../lib/toast';
import { planDiscoverSection } from '../lib/discoverLayout';
import type { DiscoverCard } from '../types/api';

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

function makeDiscoverCard(id: string, overrides: Partial<DiscoverCard> = {}): DiscoverCard {
  return {
    catalog_item_id: id,
    article_id: `art-${id}`,
    canonical_url: `https://example.com/${id}`,
    title: `Editorial Essay ${id}`,
    summary: `Deep dive summary for ${id} exploring craft and reading interfaces.`,
    authors: [{ name: 'Editorial Author', slug: 'editorial-author' }],
    source_name: 'Example Magazine',
    source_domain: 'example.com',
    publisher_icon_url: 'https://example.com/favicon.png',
    cover_image_url: `https://images.example.com/${id}.jpg`,
    cover_image_width: 1600,
    cover_image_height: 1000,
    cover_image_aspect_ratio: 1.6,
    detected_language: 'en',
    topics: ['craft'],
    reading_time_minutes: 7,
    published_at: '2026-12-20T00:00:00Z',
    content_kind: 'article',
    reason: {
      reason_type: 'editorial_pick',
      label: 'Editorial Pick',
      is_external_signal: false,
    },
    is_saved: false,
    ...overrides,
  };
}

describe('Discover Editorial Magazine Layout & Discover-to-Reader Preview Flow', () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    localStorage.clear();
    sessionStorage.clear();
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.restoreAllMocks();
  });

  it('plans Lead Hero (preferring wide artwork), visual grid, and coverless editorial text rows without dropping cards', () => {
    const standard = makeDiscoverCard('c1', { cover_image_aspect_ratio: 1.5 });
    const wide = makeDiscoverCard('c2', { cover_image_aspect_ratio: 2.0 });
    const third = makeDiscoverCard('c3', { cover_image_aspect_ratio: 1.6 });
    const coverless = makeDiscoverCard('c4', { cover_image_url: null });

    const planned = planDiscoverSection([standard, wide, third, coverless], 'top_picks');
    expect(planned.leadHero?.catalog_item_id).toBe('c2');
    expect(planned.visualGrid.map((c) => c.catalog_item_id)).toEqual(['c1', 'c3']);
    expect(planned.editorialText.map((c) => c.catalog_item_id)).toEqual(['c4']);

    // Failed cover falls back cleanly to editorial text row
    const afterFailure = planDiscoverSection(
      [standard, wide, third, coverless],
      'top_picks',
      new Set(['c1']),
    );
    expect(afterFailure.visualGrid.map((c) => c.catalog_item_id)).toEqual(['c3']);
    expect(afterFailure.editorialText.map((c) => c.catalog_item_id)).toEqual(['c1', 'c4']);
  });

  it('renders Discover photography with zero Save/Share/ExternalLink buttons and flows cleanly into Reader preview -> Save to Queue', async () => {
    const user = userEvent.setup();
    const heroCard = makeDiscoverCard('hero', {
      title: 'Lead Magazine Feature on Calm Reading',
      cover_image_url: 'https://images.example.com/hero.jpg',
      cover_image_aspect_ratio: 1.9,
    });
    const gridCard = makeDiscoverCard('grid-1', {
      title: 'Visual Grid Essay',
      source_name: 'Mongabay',
      source_domain: 'news.mongabay.com',
      publisher_icon_url: null,
      cover_image_url: 'https://images.example.com/grid-1.jpg',
    });
    const textCard = makeDiscoverCard('text-1', {
      title: 'Coverless Editorial Text Piece',
      cover_image_url: null,
    });

    const extractCalls: Array<{ url: string; context?: string }> = [];
    const importCalls: Array<{ url: string }> = [];

    const savedLibraryItem = {
      id: 'saved-item-99',
      article_id: 'art-hero',
      state: 'queue',
      queue_order: 1000,
      is_pinned: false,
      is_favorite: false,
      tags: ['craft'],
      note: '',
      progress_ratio: 0,
      is_completed: false,
      read_revision: 1,
      saved_via: 'manual',
      import_status: 'ready',
      saved_at: '2026-12-22T10:00:00Z',
      article: {
        id: 'art-hero',
        source_type: 'web',
        canonical_url: heroCard.canonical_url,
        source_domain: 'example.com',
        title: heroCard.title,
        authors: ['Editorial Author'],
        detected_language: 'en',
        access_state: 'public_full',
        word_count: 1400,
        content_version: 1,
      },
    };

    let resolveSavedContent!: () => void;
    const savedContentDeferred = new Promise<void>((resolve) => {
      resolveSavedContent = resolve;
    });

    globalThis.fetch = vi.fn(async (input, init) => {
      const url = String(input);
      if (url.includes('/v1/discover/feed')) {
        return new Response(
          JSON.stringify({
            personalization_state: 'personalized',
            generated_at: '2026-12-22T00:00:00Z',
            sections: [
              {
                section_key: 'top_picks',
                title: 'Top Stories',
                subtitle: 'Editorial standouts',
                layout: 'carousel_hero',
                has_more: false,
                cards: [heroCard, gridCard, textCard],
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/extract')) {
        const body = JSON.parse(String(init?.body || '{}')) as { url: string; context?: string };
        extractCalls.push(body);
        return new Response(
          JSON.stringify({
            title: heroCard.title,
            authors: ['Editorial Author'],
            site_name: 'Example Magazine',
            hero_image_url: heroCard.cover_image_url,
            estimated_reading_minutes: 7,
            canonical_url: heroCard.canonical_url,
            blocks: [
              {
                locator_id: 'blk_v1_0000',
                position: 0,
                block_type: 'paragraph',
                level: null,
                plain_text: 'Full extracted body rendered directly in Reader preview.',
                rich_spans: [],
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/library/imports') && init?.method === 'POST') {
        const body = JSON.parse(String(init.body || '{}')) as { url: string };
        importCalls.push(body);
        return new Response(
          JSON.stringify({
            deduplicated: false,
            import_job_id: null,
            library_item: savedLibraryItem,
          }),
          { status: 201 },
        );
      }
      if (url.endsWith('/v1/library/items/saved-item-99/content')) {
        await savedContentDeferred;
        return new Response(
          JSON.stringify({
            schema_version: 1,
            article_id: 'art-hero',
            content_version: 1,
            detected_language: 'en',
            blocks: [
              {
                locator_id: 'blk_v1_saved_0',
                position: 0,
                block_type: 'paragraph',
                level: null,
                plain_text: 'Persisted library body with highlights unlocked.',
                rich_spans: [],
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/v1/library/items/saved-item-99')) {
        return new Response(JSON.stringify(savedLibraryItem), { status: 200 });
      }
      if (url.includes('/annotations')) {
        return new Response(JSON.stringify({ items: [] }), { status: 200 });
      }
      return new Response(JSON.stringify({ items: [] }), { status: 200 });
    });

    render(
      <ThemeProvider>
        <SidebarProvider>
          <ToastProvider>
            <MemoryRouter initialEntries={['/discover']}>
              <Routes>
                <Route path="/discover" element={<DiscoverPage />} />
                <Route
                  path="/discover/read"
                  element={<ReaderPage key="discover-preview" mode="discover-preview" />}
                />
                <Route path="/item/:id" element={<ReaderPage key="library" />} />
              </Routes>
            </MemoryRouter>
          </ToastProvider>
        </SidebarProvider>
      </ThemeProvider>,
    );

    await waitFor(() => {
      expect(screen.getByTestId('discover-lead-hero')).toBeInTheDocument();
    });

    // Cover photography renders with no-referrer policy
    const heroImg = within(screen.getByTestId('discover-lead-hero')).getAllByRole('presentation')[0] as HTMLImageElement;
    expect(heroImg.getAttribute('src')).toBe('https://images.example.com/hero.jpg');
    expect(heroImg.getAttribute('referrerpolicy')).toBe('no-referrer');

    // Redundant filler subtitles must not stack above Top Stories
    expect(
      screen.queryByText(/Editorial essays and long-form journalism curated for focused reading/i),
    ).not.toBeInTheDocument();
    expect(screen.queryByText('Editorial standouts')).not.toBeInTheDocument();

    // Publisher monogram derives from display label ('Mongabay' -> 'M', not 'N' from news.mongabay.com)
    const gridCardBeforeErr = screen.getByTestId('discover-card-grid-1');
    expect(within(gridCardBeforeErr).getByText('M')).toBeInTheDocument();

    // Visual grid + coverless text rows both present
    expect(screen.getByTestId('discover-visual-grid-top_picks')).toHaveTextContent(
      'Visual Grid Essay',
    );
    expect(screen.getByTestId('discover-text-rows-top_picks')).toHaveTextContent(
      'Coverless Editorial Text Piece',
    );

    // ZERO Save / Saved / External-Link buttons on Discover cards
    const sectionsEl = screen.getByTestId('discover-sections');
    expect(within(sectionsEl).queryByRole('button', { name: /^save$/i })).not.toBeInTheDocument();
    expect(within(sectionsEl).queryByRole('button', { name: /^saved$/i })).not.toBeInTheDocument();
    expect(within(sectionsEl).queryByRole('link')).not.toBeInTheDocument();

    // Runtime broken image on grid card seamlessly moves it to editorial text rows
    const gridCardEl = screen.getByTestId('discover-card-grid-1');
    const gridCover = gridCardEl.querySelector('img[src="https://images.example.com/grid-1.jpg"]');
    expect(gridCover).not.toBeNull();
    fireEvent.error(gridCover!);
    expect(screen.getByTestId('discover-text-rows-top_picks')).toHaveTextContent(
      'Visual Grid Essay',
    );

    // Click Lead Hero -> opens Discover Reader preview via POST /v1/extract
    await user.click(screen.getByTestId('discover-card-hero'));

    await waitFor(() => {
      expect(
        screen.getByText('Full extracted body rendered directly in Reader preview.'),
      ).toBeInTheDocument();
    });
    expect(extractCalls).toEqual([{ url: heroCard.canonical_url, context: 'discover' }]);
    expect(screen.getByTestId('reader-back')).toHaveTextContent('Discover');
    expect(screen.getByTestId('reader-share')).toBeInTheDocument();
    expect(screen.getByTestId('reader-save-to-queue')).toBeInTheDocument();

    // Click Save to Queue inside Reader -> upgrades to REAL <ReaderPage /> on /item/:id with ZERO "Article not found." flash!
    await user.click(screen.getByTestId('reader-save-to-queue'));
    await waitFor(() => {
      expect(importCalls).toHaveLength(1);
    });
    // While persisted article content is still in flight, NEVER flash "Article not found."
    expect(screen.queryByText('Article not found.')).not.toBeInTheDocument();

    resolveSavedContent();
    await waitFor(() => {
      expect(
        screen.getByText('Persisted library body with highlights unlocked.'),
      ).toBeInTheDocument();
    });
    expect(screen.queryByText('Article not found.')).not.toBeInTheDocument();
    expect(screen.getByTestId('reader-top-notebook-toggle')).toBeInTheDocument();
    expect(importCalls).toEqual([
      { url: heroCard.canonical_url, saved_via: 'manual', tags: ['craft'] },
    ]);
  });

  it('rejects non-http(s) preview targets (mailto:, javascript:, data:) without calling /v1/extract, and omits Share/Open Original for mailto: library items', async () => {
    const extractSpy = vi.fn();
    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/extract')) {
        extractSpy(url);
        return new Response('{}', { status: 200 });
      }
      if (url.endsWith('/v1/library/items/mailto-item/content')) {
        return new Response(
          JSON.stringify({
            schema_version: 1,
            article_id: 'art-m',
            content_version: 1,
            detected_language: 'en',
            blocks: [
              {
                locator_id: 'blk_m',
                position: 0,
                block_type: 'paragraph',
                plain_text: 'Body text',
              },
            ],
          }),
          { status: 200 },
        );
      }
      if (url.endsWith('/v1/library/items/mailto-item')) {
        return new Response(
          JSON.stringify({
            id: 'mailto-item',
            article_id: 'art-m',
            state: 'queue',
            queue_order: 1,
            is_pinned: false,
            is_favorite: false,
            tags: [],
            note: '',
            progress_ratio: 0,
            is_completed: false,
            read_revision: 1,
            saved_via: 'manual',
            import_status: 'ready',
            saved_at: '2026-12-22T10:00:00Z',
            article: {
              id: 'art-m',
              source_type: 'web',
              canonical_url: 'mailto:evil@example.com',
              source_domain: 'example.com',
              title: 'Mailto Canonical Item',
              authors: [],
              detected_language: 'en',
              access_state: 'public_full',
              word_count: 50,
              content_version: 1,
            },
          }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify({ items: [] }), { status: 200 });
    });

    for (const unsafeUrl of [
      'javascript:alert(1)',
      'mailto:evil@example.com',
      'data:text/html,<script>alert(1)</script>',
      'blob:https://example.com/123',
    ]) {
      const { unmount } = render(
        <ThemeProvider>
          <SidebarProvider>
            <ToastProvider>
              <MemoryRouter
                initialEntries={[`/discover/read?url=${encodeURIComponent(unsafeUrl)}`]}
              >
                <Routes>
                  <Route
                    path="/discover/read"
                    element={<ReaderPage key="discover-preview" mode="discover-preview" />}
                  />
                </Routes>
              </MemoryRouter>
            </ToastProvider>
          </SidebarProvider>
        </ThemeProvider>,
      );

      await waitFor(() => {
        expect(screen.getByText(/Unsupported article link/i)).toBeInTheDocument();
      });
      unmount();
    }

    expect(extractSpy).not.toHaveBeenCalled();

    // Library item with mailto: canonical_url must NOT render Share or Open Original controls
    render(
      <ThemeProvider>
        <SidebarProvider>
          <ToastProvider>
            <MemoryRouter initialEntries={['/item/mailto-item']}>
              <Routes>
                <Route path="/item/:id" element={<ReaderPage key="library" />} />
              </Routes>
            </MemoryRouter>
          </ToastProvider>
        </SidebarProvider>
      </ThemeProvider>,
    );

    await waitFor(() => {
      expect(screen.getByTestId('editorial-article')).toBeInTheDocument();
    });
    expect(screen.queryByTestId('reader-share')).not.toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Open original article' })).not.toBeInTheDocument();
  });
});
