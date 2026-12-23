import { describe, expect, it, vi } from 'vitest';
import { render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { NotebookDrawer } from '../components/NotebookDrawer';
import type { Annotation, ContentBlock, LibraryItem } from '../types/api';

const MOCK_ITEM: LibraryItem = {
  id: 'item-1',
  article_id: 'art-1',
  state: 'queue',
  queue_order: 1000,
  is_pinned: false,
  is_favorite: false,
  tags: ['essays'],
  note: '',
  progress_ratio: 0.2,
  is_completed: false,
  read_revision: 1,
  saved_via: 'manual',
  import_status: 'ready',
  saved_at: '2026-12-20T12:00:00Z',
  article: {
    id: 'art-1',
    source_type: 'web',
    canonical_url: 'https://paulgraham.com/read.html',
    source_domain: 'paulgraham.com',
    title: 'The Need to Read',
    authors: ['Paul Graham'],
    published_at: '2022-11-01T00:00:00Z',
    detected_language: 'en',
    access_state: 'public_full',
    word_count: 1400,
    content_version: 1,
  },
};

const MOCK_BLOCKS: ContentBlock[] = [
  { locator_id: 'blk_0', position: 0, block_type: 'paragraph', plain_text: 'Opening paragraph.' },
  { locator_id: 'blk_1', position: 1, block_type: 'paragraph', plain_text: 'Middle paragraph.' },
  { locator_id: 'blk_2', position: 2, block_type: 'paragraph', plain_text: 'Closing paragraph.' },
];

const MOCK_ANNOTATIONS: Annotation[] = [
  {
    id: 'ann-end',
    library_item_id: 'item-1',
    article_id: 'art-1',
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_2',
    end_locator_id: 'blk_2',
    start_offset: 0,
    end_offset: 7,
    quoted_text: 'Closing',
    note_body: '',
    color: 'yellow',
    view_language: 'en',
    view_mode: 'original',
    source_context: 'reader',
    created_at: '2026-12-20T12:02:00Z',
    updated_at: '2026-12-20T12:02:00Z',
  },
  {
    id: 'ann-start',
    library_item_id: 'item-1',
    article_id: 'art-1',
    content_version: 1,
    kind: 'highlight',
    start_locator_id: 'blk_0',
    end_locator_id: 'blk_0',
    start_offset: 0,
    end_offset: 7,
    quoted_text: 'Opening',
    note_body: 'Strong thesis',
    color: 'blue',
    view_language: 'en',
    view_mode: 'original',
    source_context: 'reader',
    created_at: '2026-12-20T12:01:00Z',
    updated_at: '2026-12-20T12:01:00Z',
  },
  {
    id: 'ann-open-web',
    library_item_id: 'item-1',
    article_id: 'art-1',
    content_version: 1,
    kind: 'highlight',
    start_locator_id: '',
    end_locator_id: '',
    start_offset: 0,
    end_offset: 0,
    quoted_text: 'Unresolved open web quote',
    note_body: '',
    color: 'pink',
    view_language: 'en',
    view_mode: 'original',
    source_context: 'web',
    created_at: '2026-12-20T12:03:00Z',
    updated_at: '2026-12-20T12:03:00Z',
  },
];

describe('NotebookDrawer', () => {
  it('renders Article Note first, orders highlights by document progress, marks Open Web pills, and saves notes', async () => {
    const user = userEvent.setup();
    const onSaveAnnotationNote = vi.fn().mockResolvedValue(undefined);
    const onJumpToAnnotation = vi.fn();
    const onExportMarkdown = vi.fn();
    const onDeleteAnnotation = vi.fn().mockResolvedValue(undefined);

    render(
      <NotebookDrawer
        open={true}
        item={MOCK_ITEM}
        blocks={MOCK_BLOCKS}
        annotations={MOCK_ANNOTATIONS}
        focusedAnnotationId="ann-end"
        onClose={vi.fn()}
        onExportMarkdown={onExportMarkdown}
        onSaveArticleNote={vi.fn().mockResolvedValue(undefined)}
        onSaveAnnotationNote={onSaveAnnotationNote}
        onDeleteAnnotation={onDeleteAnnotation}
        onJumpToAnnotation={onJumpToAnnotation}
      />,
    );

    const desktopPanel = screen.getByTestId('notebook-drawer');
    expect(within(desktopPanel).getByTestId('notebook-article-note')).toBeInTheDocument();

    // Header should not duplicate the article title and highlight entries should render flat (no nested card-in-card)
    expect(within(desktopPanel).queryByText('The Need to Read')).not.toBeInTheDocument();
    const cards = within(desktopPanel).getAllByTestId(/^notebook-card-(?!menu)/);
    expect(cards.map((c) => c.getAttribute('data-testid'))).toEqual([
      'notebook-card-ann-start',
      'notebook-card-ann-end',
      'notebook-card-ann-open-web',
    ]);
    for (const card of cards) {
      expect(card.className).not.toContain('bg-[var(--bg-card)]');
    }

    expect(within(desktopPanel).getByTestId('open-web-pill-ann-open-web')).toHaveTextContent(
      'Open Web',
    );

    await user.click(within(desktopPanel).getByText('“Opening”'));
    expect(onJumpToAnnotation).toHaveBeenCalledWith(MOCK_ANNOTATIONS[1]);

    const noteInput = within(desktopPanel).getByTestId('notebook-note-input-ann-end');
    await user.type(noteInput, 'Great conclusion!');
    await user.click(within(desktopPanel).getByTestId('notebook-note-submit-ann-end'));
    expect(onSaveAnnotationNote).toHaveBeenCalledWith('ann-end', 'Great conclusion!');

    // Overflow menu exposes NotebookView.swift actions including Delete highlight
    await user.click(within(desktopPanel).getByTestId('notebook-card-menu-ann-start'));
    await user.click(within(desktopPanel).getByRole('menuitem', { name: 'Delete highlight' }));
    expect(onDeleteAnnotation).toHaveBeenCalledWith('ann-start');

    await user.click(within(desktopPanel).getByTestId('notebook-export-md'));
    expect(onExportMarkdown).toHaveBeenCalledTimes(1);
  });
});
