import { describe, expect, it, vi } from 'vitest';
import { ApiError, ReaderPodApiClient } from '../lib/api';

describe('ReaderPodApiClient', () => {
  it('attaches Bearer token and Idempotency-Key on annotation creation', async () => {
    const fetchMock = vi.fn().mockResolvedValue(
      new Response(
        JSON.stringify({
          id: '11111111-1111-1111-1111-111111111111',
          library_item_id: 'item-1',
          article_id: 'art-1',
          content_version: 1,
          kind: 'highlight',
          start_locator_id: 'blk_v1_0000_11111111',
          end_locator_id: 'blk_v1_0000_11111111',
          start_offset: 0,
          end_offset: 5,
          quoted_text: 'Hello',
          note_body: '',
          color: 'yellow',
          view_language: 'en',
          view_mode: 'original',
          created_at: '2026-12-22T00:00:00Z',
          updated_at: '2026-12-22T00:00:00Z',
        }),
        { status: 201, headers: { 'Content-Type': 'application/json' } },
      ),
    );

    const client = new ReaderPodApiClient({
      getToken: async () => 'clerk_jwt_sample',
      fetchImpl: fetchMock,
    });

    const created = await client.createItemAnnotation('item-1', {
      id: '11111111-1111-1111-1111-111111111111',
      kind: 'highlight',
      content_version: 1,
      start_locator_id: 'blk_v1_0000_11111111',
      end_locator_id: 'blk_v1_0000_11111111',
      start_offset: 0,
      end_offset: 5,
      quoted_text: 'Hello',
      color: 'yellow',
      view_language: 'en',
      view_mode: 'original',
      source_context: 'reader',
    });

    expect(created.id).toBe('11111111-1111-1111-1111-111111111111');
    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe('/v1/reader-audio/library/items/item-1/annotations');
    const headers = init.headers as Record<string, string>;
    expect(headers.Authorization).toBe('Bearer clerk_jwt_sample');
    expect(headers['Idempotency-Key'].length).toBeGreaterThanOrEqual(8);
  });

  it('retries GET on 429 honoring Retry-After and surfaces structured ApiError on 404', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ code: 'rate_limited', message: 'Slow down' }), {
          status: 429,
          headers: { 'Retry-After': '0' },
        }),
      )
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ tags: [{ name: 'essays', count: 3 }] }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        }),
      );

    const client = new ReaderPodApiClient({
      getToken: async () => 'tok',
      fetchImpl: fetchMock,
    });

    const tagsRes = await client.listTags();
    expect(tagsRes.tags).toEqual([{ name: 'essays', count: 3 }]);
    expect(fetchMock).toHaveBeenCalledTimes(2);

    const notFoundFetch = vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ code: 'not_found', message: 'Missing item' }), {
        status: 404,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    const client404 = new ReaderPodApiClient({
      getToken: async () => 'tok',
      fetchImpl: notFoundFetch,
    });

    await expect(client404.getLibraryItem('missing-id')).rejects.toThrow(ApiError);
    expect(notFoundFetch).toHaveBeenCalledTimes(1);
  });

  it('paginates listAllNotebookAnnotations across next_cursor pages without truncating at 20', async () => {
    const makeEntry = (id: string) => ({
      annotation: {
        id,
        library_item_id: 'item-1',
        article_id: 'art-1',
        content_version: 1,
        kind: 'highlight',
        start_locator_id: 'blk_0',
        end_locator_id: 'blk_0',
        start_offset: 0,
        end_offset: 5,
        quoted_text: `Quote ${id}`,
        note_body: '',
        color: 'yellow',
        view_language: 'en',
        view_mode: 'original',
        created_at: '2026-12-22T00:00:00Z',
        updated_at: '2026-12-22T00:00:00Z',
      },
      article_title: 'Article',
      source_domain: 'example.com',
      tags: [],
    });

    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            items: [makeEntry('a1'), makeEntry('a2')],
            next_cursor: 'cur_page_2',
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        ),
      )
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            items: [makeEntry('a3')],
            next_cursor: null,
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } },
        ),
      );

    const client = new ReaderPodApiClient({
      getToken: async () => 'tok',
      fetchImpl: fetchMock,
    });

    const res = await client.listAllNotebookAnnotations({ q: 'Quote' });
    expect(res.items.map((e) => e.annotation.id)).toEqual(['a1', 'a2', 'a3']);
    expect(res.next_cursor).toBeNull();
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(fetchMock.mock.calls[0][0]).toBe('/v1/reader-audio/notebook/annotations?q=Quote');
    expect(fetchMock.mock.calls[1][0]).toBe(
      '/v1/reader-audio/notebook/annotations?q=Quote&cursor=cur_page_2',
    );
  });
});
