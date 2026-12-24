import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom';
import { AppShell } from '../components/AppShell';
import { LibraryListPage } from '../pages/LibraryListPage';
import { ReaderPage } from '../pages/ReaderPage';
import { SidebarProvider } from '../lib/sidebar';
import { ThemeProvider } from '../lib/theme';
import { ToastProvider } from '../lib/toast';
import type { ArticleContentPayload, LibraryItem } from '../types/api';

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
  ReaderPodAccountMenu: ({ menuPlacement }: { menuPlacement?: string }) => (
    <div data-testid="mock-account-menu" data-placement={menuPlacement ?? 'down'}>
      AJ
    </div>
  ),
}));

const SAMPLE_ITEM: LibraryItem = {
  id: 'item-1',
  article_id: 'art-1',
  state: 'queue',
  queue_order: 1000,
  is_pinned: false,
  is_favorite: false,
  tags: ['essays'],
  note: 'Test note',
  progress_ratio: 0.25,
  is_completed: false,
  read_revision: 1,
  saved_via: 'manual',
  import_status: 'ready',
  saved_at: '2026-12-22T09:00:00Z',
  article: {
    id: 'art-1',
    source_type: 'web',
    canonical_url: 'https://example.com/essay',
    source_domain: 'example.com',
    title: 'Calm Reading Interfaces',
    authors: ['ReaderPod Editorial'],
    published_at: '2026-12-01T00:00:00Z',
    detected_language: 'en',
    access_state: 'public_full',
    word_count: 1200,
    content_version: 1,
  },
};

const SAMPLE_CONTENT: ArticleContentPayload = {
  schema_version: 1,
  article_id: 'art-1',
  content_version: 1,
  detected_language: 'en',
  content_format: 'markdown_v1',
  blocks: [
    {
      locator_id: 'blk_1',
      position: 0,
      block_type: 'paragraph',
      level: null,
      plain_text: 'A standard desktop left sidebar keeps reading navigation effortless.',
      rich_spans: [],
    },
  ],
};

function renderWithProviders(ui: React.ReactNode, initialPath = '/queue') {
  return render(
    <ThemeProvider>
      <SidebarProvider>
        <ToastProvider>
          <MemoryRouter initialEntries={[initialPath]}>
            <Routes>
              <Route path="/item/:id" element={ui} />
              <Route path="*" element={ui} />
            </Routes>
          </MemoryRouter>
        </ToastProvider>
      </SidebarProvider>
    </ThemeProvider>,
  );
}

describe('Desktop Left-Sidebar AppShell & ReaderPage integration', () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    localStorage.clear();
    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      writable: true,
      value: 1440,
    });
    globalThis.fetch = vi.fn(async () => new Response(JSON.stringify({ items: [] }), { status: 200 }));
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.restoreAllMocks();
  });

  it('renders canonical 4-tab READING nav, iPadRootSplitView LIBRARY links (Notebook + Archive), live pills, and zero top floating tab bar', () => {
    renderWithProviders(
      <AppShell queueUnreadCount={4} notebookEntryCount={7}>
        <h1>Queue</h1>
      </AppShell>,
      '/queue',
    );

    const sidebar = screen.getByTestId('app-sidebar');
    expect(sidebar).toBeInTheDocument();
    expect(sidebar.querySelector('img[src="/app-icon.png"]')).toBeInTheDocument();

    // Exact 4 primary tabs in AGENTS.md §1 canonical order
    const primaryNav = screen.getByTestId('sidebar-primary-nav');
    const primaryLinks = within(primaryNav).getAllByRole('link');
    expect(primaryLinks.map((el) => el.getAttribute('href'))).toEqual([
      '/discover',
      '/feeds',
      '/queue',
      '/search',
    ]);
    expect(primaryLinks.map((el) => el.getAttribute('data-testid'))).toEqual([
      'nav-discover',
      'nav-feeds',
      'nav-queue',
      'nav-search',
    ]);

    // Live Queue unread badge pill + Notebook count pill
    expect(screen.getByTestId('nav-queue-count')).toHaveTextContent('4');
    expect(screen.getByTestId('nav-notebook-count')).toHaveTextContent('7');

    // Secondary LIBRARY section links aligned with iPadRootSplitView.swift (Notebook + Archive)
    const libraryNav = screen.getByTestId('sidebar-library-nav');
    const libraryLinks = within(libraryNav).getAllByRole('link');
    expect(libraryLinks.map((el) => el.getAttribute('href'))).toEqual([
      '/highlights',
      '/archive',
    ]);
    expect(libraryLinks.map((el) => el.getAttribute('data-testid'))).toEqual([
      'nav-notebook',
      'nav-archive',
    ]);

    // Sidebar CTA + bottom footer theme toggle + upward-opening account menu
    expect(within(sidebar).getByTestId('sidebar-save-url')).toHaveTextContent('Save Link');
    expect(within(sidebar).getByTestId('theme-toggle-light')).toBeInTheDocument();
    expect(within(sidebar).getByTestId('theme-toggle-dark')).toBeInTheDocument();
    expect(within(sidebar).getByTestId('theme-toggle-system')).toBeInTheDocument();
    expect(within(sidebar).getByTestId('mock-account-menu')).toHaveAttribute(
      'data-placement',
      'up',
    );

    // ZERO top floating capsule tab bar on desktop: mobile topbar is lg:hidden and has no <nav>
    const mobileTopbar = screen.getByTestId('mobile-topbar');
    expect(mobileTopbar.className).toContain('lg:hidden');
    expect(within(mobileTopbar).queryByRole('navigation')).not.toBeInTheDocument();
    expect(screen.queryByTestId('mobile-nav-queue')).not.toBeInTheDocument();
  });

  it('hides Queue unread count pill when count is 0', () => {
    renderWithProviders(
      <AppShell queueUnreadCount={0} notebookEntryCount={0}>
        <h1>Queue</h1>
      </AppShell>,
      '/queue',
    );

    expect(screen.queryByTestId('nav-queue-count')).not.toBeInTheDocument();
    expect(screen.queryByTestId('nav-notebook-count')).not.toBeInTheDocument();
  });

  it('collapses and expands desktop sidebar via toggle button and `[` shortcut, ignoring editable inputs', async () => {
    const user = userEvent.setup();
    renderWithProviders(
      <AppShell queueUnreadCount={2}>
        <input aria-label="Quick capture" />
      </AppShell>,
      '/queue',
    );

    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();
    expect(screen.queryByTestId('sidebar-expand-btn')).not.toBeInTheDocument();

    // Collapse via sidebar button
    await user.click(screen.getByTestId('sidebar-collapse-btn'));
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();
    expect(screen.getByTestId('sidebar-expand-btn')).toBeInTheDocument();

    // Expand via expand button
    await user.click(screen.getByTestId('sidebar-expand-btn'));
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();

    // `[` inside an input must NOT collapse sidebar
    const input = screen.getByLabelText('Quick capture');
    input.focus();
    fireEvent.keyDown(input, { key: '[' });
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();

    // `[` outside inputs collapses and re-opens sidebar
    input.blur();
    fireEvent.keyDown(window, { key: '[' });
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();

    fireEvent.keyDown(window, { key: '[' });
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();
  });

  it('opens and dismisses narrow viewport slide-over drawer via mobile Menu button', async () => {
    const user = userEvent.setup();
    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      writable: true,
      value: 430,
    });
    localStorage.setItem('readerpod.sidebarOpen', '0');

    renderWithProviders(
      <AppShell queueUnreadCount={1}>
        <h1>Queue</h1>
      </AppShell>,
      '/queue',
    );

    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();

    await user.click(screen.getByTestId('mobile-menu-button'));
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();
    expect(screen.getByTestId('sidebar-mobile-backdrop')).toBeInTheDocument();

    await user.click(screen.getByTestId('sidebar-mobile-backdrop'));
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();

    // Reopen and verify Escape closes the mobile slide-over drawer
    await user.click(screen.getByTestId('mobile-menu-button'));
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();
  });

  it('handles `/` and Cmd/Ctrl+K shortcuts outside editable fields without hijacking input, textarea, or contenteditable', () => {
    function LocationEcho() {
      const loc = useLocation();
      return <div data-testid="current-path">{loc.pathname}</div>;
    }

    render(
      <ThemeProvider>
        <SidebarProvider>
          <ToastProvider>
            <MemoryRouter initialEntries={['/queue']}>
              <Routes>
                <Route
                  path="/queue"
                  element={
                    <AppShell queueUnreadCount={2} notebookEntryCount={0}>
                      <LocationEcho />
                      <input aria-label="Text input" />
                      <textarea aria-label="Note textarea" />
                      <div
                        contentEditable="true"
                        suppressContentEditableWarning
                        data-testid="editable-div"
                      >
                        <span data-testid="editable-child">Draft text</span>
                      </div>
                    </AppShell>
                  }
                />
                <Route
                  path="/search"
                  element={
                    <AppShell queueUnreadCount={2} notebookEntryCount={0}>
                      <LocationEcho />
                      <input data-testid="search-library-input" aria-label="Search your library" />
                    </AppShell>
                  }
                />
              </Routes>
            </MemoryRouter>
          </ToastProvider>
        </SidebarProvider>
      </ThemeProvider>,
    );

    // Must NOT hijack typing inside <input>, <textarea>, or contenteditable (including child node)
    const input = screen.getByLabelText('Text input');
    const textarea = screen.getByLabelText('Note textarea');
    const editableDiv = screen.getByTestId('editable-div');
    const editableChild = screen.getByTestId('editable-child');

    for (const target of [input, textarea, editableDiv, editableChild]) {
      fireEvent.keyDown(target, { key: '/' });
      fireEvent.keyDown(target, { key: 'k', metaKey: true });
      fireEvent.keyDown(target, { key: 'k', ctrlKey: true });
      expect(screen.getByTestId('current-path')).toHaveTextContent('/queue');
    }

    // Outside editable fields, `/` navigates to /search
    fireEvent.keyDown(window, { key: '/' });
    expect(screen.getByTestId('current-path')).toHaveTextContent('/search');

    // When already on /search, Cmd+K and Ctrl+K focus the search input
    const searchInput = screen.getByTestId('search-library-input');
    searchInput.blur();
    fireEvent.keyDown(window, { key: 'k', metaKey: true });
    expect(document.activeElement).toBe(searchInput);

    searchInput.blur();
    fireEvent.keyDown(window, { key: 'k', ctrlKey: true });
    expect(document.activeElement).toBe(searchInput);
  });

  it('navigates to /search on Cmd+K / Ctrl+K from non-search routes outside inputs', () => {
    function LocationEcho() {
      const loc = useLocation();
      return <div data-testid="current-path">{loc.pathname}</div>;
    }

    render(
      <ThemeProvider>
        <SidebarProvider>
          <ToastProvider>
            <MemoryRouter initialEntries={['/feeds']}>
              <Routes>
                <Route
                  path="/feeds"
                  element={
                    <AppShell queueUnreadCount={1} notebookEntryCount={0}>
                      <LocationEcho />
                    </AppShell>
                  }
                />
                <Route
                  path="/search"
                  element={
                    <AppShell queueUnreadCount={1} notebookEntryCount={0}>
                      <LocationEcho />
                    </AppShell>
                  }
                />
              </Routes>
            </MemoryRouter>
          </ToastProvider>
        </SidebarProvider>
      </ThemeProvider>,
    );

    fireEvent.keyDown(window, { key: 'k', metaKey: true });
    expect(screen.getByTestId('current-path')).toHaveTextContent('/search');
  });

  it('preserves global sidebar Queue unread badge when filtering Queue by sourceType', async () => {
    const user = userEvent.setup();
    const secondItem: LibraryItem = {
      ...SAMPLE_ITEM,
      id: 'item-2',
      article_id: 'art-2',
      article: {
        ...SAMPLE_ITEM.article,
        id: 'art-2',
        title: 'Second Unread Essay',
      },
    };

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.includes('/v1/library/items')) {
        const parsed = new URL(url, 'http://localhost');
        const st = parsed.searchParams.get('source_type');
        const items = st === 'pdf' ? [] : [SAMPLE_ITEM, secondItem];
        return new Response(JSON.stringify({ items, next_cursor: null }), { status: 200 });
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    renderWithProviders(<LibraryListPage view="queue" />, '/queue');

    await waitFor(() => {
      expect(screen.getByTestId('nav-queue-count')).toHaveTextContent('2');
    });

    // Queue must NOT render redundant inline URL input bar (Save Link lives in left sidebar)
    expect(screen.queryByTestId('quick-save-url-input')).not.toBeInTheDocument();

    // Apply PDF content type filter (returns 0 items) — global Queue unread badge must stay 2!
    await user.selectOptions(screen.getByLabelText('Content type filter'), 'pdf');

    await waitFor(() => {
      expect(screen.getByTestId('queue-empty-state')).toBeInTheDocument();
    });
    expect(screen.getByTestId('nav-queue-count')).toHaveTextContent('2');
  });

  it('ReaderPage defaults with sidebar collapsed, toggles Left Sidebar, and supports `/` & Cmd+K without hijacking inputs', async () => {
    const user = userEvent.setup();
    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      if (url.endsWith('/v1/library/items/item-1/content')) {
        return new Response(JSON.stringify(SAMPLE_CONTENT), { status: 200 });
      }
      if (url.endsWith('/v1/library/items/item-1')) {
        return new Response(JSON.stringify(SAMPLE_ITEM), { status: 200 });
      }
      if (url.includes('/annotations')) {
        return new Response(JSON.stringify({ items: [] }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    render(
      <ThemeProvider>
        <SidebarProvider>
          <ToastProvider>
            <MemoryRouter initialEntries={['/item/item-1?notebook=1']}>
              <Routes>
                <Route path="/item/:id" element={<ReaderPage />} />
                <Route path="/search" element={<div data-testid="search-route-reached">Search</div>} />
              </Routes>
            </MemoryRouter>
          </ToastProvider>
        </SidebarProvider>
      </ThemeProvider>,
    );

    await waitFor(() => {
      expect(screen.getByTestId('editorial-article')).toBeInTheDocument();
    });

    // Collapsed by default in Reader, horizontal utility bar has sidebar toggle + `< Queue`
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();
    expect(screen.getByTestId('reader-sidebar-toggle')).toBeInTheDocument();
    expect(screen.getByTestId('reader-back')).toHaveTextContent('Queue');

    // Toggle sidebar open with 1 click
    await user.click(screen.getByTestId('reader-sidebar-toggle'));
    expect(screen.getByTestId('app-sidebar')).toBeInTheDocument();
    expect(screen.getByTestId('nav-queue')).toBeInTheDocument();

    // Toggle sidebar closed with `[` shortcut
    fireEvent.keyDown(window, { key: '[' });
    expect(screen.queryByTestId('app-sidebar')).not.toBeInTheDocument();

    // Shortcuts inside Notebook textarea must NOT navigate away
    const noteArea = screen.getByTestId('notebook-article-note');
    fireEvent.keyDown(noteArea, { key: '/' });
    fireEvent.keyDown(noteArea, { key: 'k', metaKey: true });
    expect(screen.getByTestId('editorial-article')).toBeInTheDocument();

    // Outside inputs, `/` navigates cleanly to /search
    fireEvent.keyDown(window, { key: '/' });
    expect(screen.getByTestId('search-route-reached')).toBeInTheDocument();
  });

  it('queries state=queue specifically for the sidebar Queue unread badge so >100 inbox/archive items never under-count Queue', async () => {
    const inboxItems = Array.from({ length: 100 }, (_, idx) => ({
      ...SAMPLE_ITEM,
      id: `inbox-${idx}`,
      article_id: `art-inbox-${idx}`,
      state: 'inbox' as const,
      note: '',
    }));
    const queueItems = [
      { ...SAMPLE_ITEM, id: 'q-1', state: 'queue' as const, is_completed: false, progress_ratio: 0 },
      { ...SAMPLE_ITEM, id: 'q-2', state: 'queue' as const, is_completed: false, progress_ratio: 0.4 },
      { ...SAMPLE_ITEM, id: 'q-3', state: 'queue' as const, is_completed: true, progress_ratio: 1 },
    ];
    const requestedUrls: string[] = [];

    globalThis.fetch = vi.fn(async (input) => {
      const url = String(input);
      requestedUrls.push(url);
      if (url.includes('/v1/library/items')) {
        const parsed = new URL(url, 'http://localhost');
        const stateParam = parsed.searchParams.get('state');
        return new Response(
          JSON.stringify({
            items: stateParam === 'queue' ? queueItems : inboxItems,
            next_cursor: null,
          }),
          { status: 200 },
        );
      }
      if (url.includes('/v1/reader-audio/notebook/annotations')) {
        return new Response(JSON.stringify({ items: [], next_cursor: null }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    });

    renderWithProviders(
      <AppShell>
        <h1>Discover</h1>
      </AppShell>,
      '/discover',
    );

    await waitFor(() => {
      expect(screen.getByTestId('nav-queue-count')).toHaveTextContent('2');
    });
    expect(requestedUrls.some((u) => u.includes('/v1/library/items') && u.includes('state=queue'))).toBe(
      true,
    );
  });
});
