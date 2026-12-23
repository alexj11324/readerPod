import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { SidebarProvider } from '../lib/sidebar';
import { ThemeProvider } from '../lib/theme';
import { ToastProvider } from '../lib/toast';
import { LibraryListPage } from '../pages/LibraryListPage';
import { SearchPage } from '../pages/SearchPage';
import { HighlightsPage } from '../pages/HighlightsPage';
import type { LibraryItem } from '../types/api';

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

function makeItem(id: string, domain: string, title: string, overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    id,
    article_id: `art-${id}`,
    state: 'queue',
    queue_order: 1000,
    is_pinned: false,
    is_favorite: false,
    tags: [],
    note: '',
    progress_ratio: 0,
    is_completed: false,
    read_revision: 1,
    saved_via: 'manual',
    import_status: 'ready',
    saved_at: '2026-12-22T09:00:00Z',
    article: {
      id: `art-${id}`,
      source_type: 'web',
      canonical_url: `https://${domain}/${id}`,
      source_domain: domain,
      title,
      authors: ['Author'],
      published_at: '2026-11-01T00:00:00Z',
      detected_language: 'en',
      access_state: 'public_full',
      word_count: 1500,
      content_version: 1,
    },
    ...overrides,
  };
}

function wrap(ui: React.ReactNode, initialPath = '/') {
  return render(
    <ThemeProvider>
      <SidebarProvider>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialPath]}>
            <Routes>
              <Route path="*" element={ui} />
            </Routes>
          </MemoryRouter>
        </ToastProvider>
      </SidebarProvider>
    </ThemeProvider>,
  );
}

describe('ReaderPod Search Directory, Queue Tip & Highlights Note-Only Items', () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    localStorage.clear();
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.restoreAllMocks();
  });

  it('renders full grouped Library Directory on Search with honest /v1/library/tags 404 fallback', async () => {
    const user = userEvent.setup();
    const items = [
      makeItem('i1', 'paulgraham.com', 'The Need to Read', { tags: ['essays'], is_favorite: true }),
      makeItem('i2', 'sspai.com', '深度阅读', { tags: ['design'] }),
      makeItem('i3', 'craigmod.com', 'Fast Software', { tags: ['craft', 'design'] }),
      makeItem('i4', 'robinsloan.com', 'Home-Cooked Meal', { tags: ['essays'] }),
      makeItem('i5', 'inkandswitch.com', 'Local-First Software', {
        tags: ['systems'],
        note: 'Standalone article note with zero highlights',
      }),
    ];

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/library/tags')) {
        return new Response(JSON.stringify({ code: 'not_found', message: 'Not Found' }), { status: 404 });
      }
      if (url.includes('/v1/library/items')) {
        return new Response(JSON.stringify({ items, next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 404 });
    });

    wrap(<SearchPage />, '/search');

    await waitFor(() => {
      expect(screen.getByTestId('search-library-directory')).toBeInTheDocument();
      expect(screen.getByTestId('directory-collection-all-library')).toHaveTextContent('5');
    });

    // Collections, Sources (4 shown + Show All Sources), Formats, Tags (derived cleanly despite 404!)
    expect(screen.getByTestId('directory-collection-favorites')).toHaveTextContent('1');
    expect(screen.getByTestId('directory-collection-highlights')).toHaveTextContent('1');
    expect(screen.getByTestId('directory-sources-toggle')).toHaveTextContent('Show All Sources');
    await user.click(screen.getByTestId('directory-sources-toggle'));
    expect(screen.getByTestId('directory-sources-toggle')).toHaveTextContent('Show Less');
    expect(screen.getByTestId('directory-format-articles')).toBeInTheDocument();
    expect(screen.getByTestId('directory-tag-design')).toHaveTextContent('2');
  });

  it('renders Queue Unread|Read segment, browser-neutral Save from your browser tip, and See how modal', async () => {
    const user = userEvent.setup();
    const items = [
      makeItem('u1', 'getreaderpod.app', 'Unread Essay', {
        progress_ratio: 0.2,
        article: {
          ...makeItem('u1', 'getreaderpod.app', 'Unread Essay').article,
          authors: ['ReaderPod'],
        },
      }),
      makeItem('r1', 'craigmod.com', 'Completed Essay', { progress_ratio: 1, is_completed: true }),
    ];

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/library/items')) {
        return new Response(JSON.stringify({ items, next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    wrap(<LibraryListPage view="queue" />, '/queue');

    await waitFor(() => {
      expect(screen.getByTestId('article-row-u1')).toBeInTheDocument();
    });

    // Overlapping author/domain ('ReaderPod' + 'getreaderpod.app') collapses cleanly with 'R' monogram
    const rowU1 = screen.getByTestId('article-row-u1');
    expect(rowU1).toHaveTextContent('ReaderPod');
    expect(rowU1).not.toHaveTextContent('getreaderpod.app');

    expect(screen.queryByTestId('article-row-r1')).not.toBeInTheDocument();
    expect(screen.getByTestId('browser-save-tip')).toHaveTextContent('Save from your browser');
    expect(screen.queryByText(/for Chrome/i)).not.toBeInTheDocument();

    await user.click(screen.getByTestId('browser-save-tip-see-how'));
    expect(screen.getByTestId('browser-save-guide-modal')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Done' }));
    await user.click(screen.getByTestId('queue-segment-read'));
    expect(screen.getByTestId('article-row-r1')).toBeInTheDocument();
  });

  it('shows article-note-only items on Notebook page with Article Note first and preserves global sidebar Notebook badge under filtering', async () => {
    const user = userEvent.setup();
    const noteOnlyItem = makeItem('note-only', 'inkandswitch.com', 'Local-First Software', {
      note: 'Key architectural reference for CRDT sync.',
    });
    const secondNoteItem = makeItem('note-two', 'paulgraham.com', 'The Need to Read', {
      note: 'Writing shapes thinking.',
    });

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/library/items')) {
        return new Response(
          JSON.stringify({ items: [noteOnlyItem, secondNoteItem], next_cursor: null }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    wrap(<HighlightsPage />, '/highlights');

    await waitFor(() => {
      expect(screen.getByTestId('highlights-article-note-note-only')).toBeInTheDocument();
      expect(screen.getByTestId('nav-notebook-count')).toHaveTextContent('2');
    });
    expect(screen.getByText('Key architectural reference for CRDT sync.')).toBeInTheDocument();

    // Typing a search filter hides unmatched cards but MUST NOT shrink global sidebar Notebook badge!
    await user.type(screen.getByLabelText('Filter highlights'), 'CRDT');
    expect(screen.getByTestId('highlights-article-note-note-only')).toBeInTheDocument();
    expect(screen.queryByTestId('highlights-article-note-note-two')).not.toBeInTheDocument();
    expect(screen.getByTestId('nav-notebook-count')).toHaveTextContent('2');
  });
});
