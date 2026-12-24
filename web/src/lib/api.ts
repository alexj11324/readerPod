import type {
  Annotation,
  AnnotationCreateRequest,
  AnnotationListResponse,
  AnnotationUpdateRequest,
  ArticleContentPayload,
  BulkLibraryActionRequest,
  BulkLibraryActionResponse,
  DiscoverFeedResponse,
  FeedDirectoryResponse,
  FeedResolveResponse,
  FeedSubscription,
  FeedSubscriptionArticlesResponse,
  FeedSubscriptionListResponse,
  ImportRequest,
  ImportResponse,
  LibraryItem,
  LibraryItemListResponse,
  LibrarySort,
  LibraryState,
  LibraryTagsResponse,
  NewsletterAlias,
  NotebookListResponse,
  OAuthAuthorizeRequest,
  OAuthAuthorizeResponse,
  ReadingProgressUpdateRequest,
  ReadingProgressUpdateResponse,
  ReadStatus,
  SourceType,
  SyncSearchResponse,
  SyncSearchScope,
  UpdateLibraryItemRequest,
  WebExtractResponse,
} from '../types/api';

export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  readonly details?: Record<string, unknown>;

  constructor(status: number, code: string, message: string, details?: Record<string, unknown>) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.code = code;
    this.details = details;
  }
}

export interface ApiClientOptions {
  baseUrl?: string;
  getToken: () => Promise<string | null>;
  fetchImpl?: typeof fetch;
  timeoutMs?: number;
  maxRetries?: number;
}

export interface ListLibraryItemsParams {
  state?: LibraryState;
  source_type?: SourceType;
  read_status?: ReadStatus;
  favorite?: boolean;
  tag?: string;
  sort?: LibrarySort;
  q?: string;
  cursor?: string;
  limit?: number;
}

function generateIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `rp_${Date.now()}_${Math.random().toString(36).slice(2, 12)}`;
}

function parseRetryAfterMs(headerVal: string | null): number | null {
  if (!headerVal) return null;
  const seconds = Number(headerVal);
  if (Number.isFinite(seconds) && seconds >= 0) {
    return Math.min(seconds * 1000, 10_000);
  }
  const dateMs = Date.parse(headerVal);
  if (!Number.isNaN(dateMs)) {
    return Math.max(0, Math.min(dateMs - Date.now(), 10_000));
  }
  return null;
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export class ReaderPodApiClient {
  private readonly baseUrl: string;
  private readonly getToken: () => Promise<string | null>;
  private readonly fetchImpl: typeof fetch;
  private readonly timeoutMs: number;
  private readonly maxRetries: number;

  constructor(options: ApiClientOptions) {
    this.baseUrl = (options.baseUrl ?? '').replace(/\/$/, '');
    this.getToken = options.getToken;
    this.fetchImpl = options.fetchImpl ?? ((...args) => globalThis.fetch(...args));
    this.timeoutMs = options.timeoutMs ?? 15_000;
    this.maxRetries = options.maxRetries ?? 2;
  }

  private async request<T>(
    path: string,
    init: {
      method?: 'GET' | 'POST' | 'PATCH' | 'DELETE';
      body?: unknown;
      idempotencyKey?: string;
      retryable?: boolean;
    } = {},
  ): Promise<T> {
    const method = init.method ?? 'GET';
    const retryable = init.retryable ?? (method === 'GET' || Boolean(init.idempotencyKey));
    const url = `${this.baseUrl}${path}`;

    let lastError: unknown;
    const totalAttempts = retryable ? this.maxRetries + 1 : 1;

    for (let attempt = 0; attempt < totalAttempts; attempt += 1) {
      const controller = new AbortController();
      const timeoutHandle = setTimeout(() => controller.abort(), this.timeoutMs);

      try {
        const token = await this.getToken();
        const headers: Record<string, string> = {
          Accept: 'application/json',
        };
        if (token) {
          headers.Authorization = `Bearer ${token}`;
        }
        if (init.body !== undefined) {
          headers['Content-Type'] = 'application/json';
        }
        if (init.idempotencyKey) {
          headers['Idempotency-Key'] = init.idempotencyKey;
        }

        const res = await this.fetchImpl(url, {
          method,
          headers,
          body: init.body !== undefined ? JSON.stringify(init.body) : undefined,
          signal: controller.signal,
        });

        clearTimeout(timeoutHandle);

        if ((res.status === 429 || res.status >= 500) && attempt < totalAttempts - 1) {
          const retryAfter = parseRetryAfterMs(res.headers.get('Retry-After'));
          const jitter = Math.floor(Math.random() * 150);
          const delayMs = retryAfter ?? 250 * 2 ** attempt + jitter;
          await sleep(delayMs);
          continue;
        }

        if (res.status === 204) {
          return undefined as T;
        }

        const text = await res.text();
        let parsed: Record<string, unknown> | null = null;
        if (text) {
          try {
            parsed = JSON.parse(text) as Record<string, unknown>;
          } catch {
            parsed = null;
          }
        }

        if (!res.ok) {
          const code =
            (typeof parsed?.code === 'string' && parsed.code) ||
            (typeof parsed?.error_code === 'string' && parsed.error_code) ||
            `http_${res.status}`;
          const message =
            (typeof parsed?.message === 'string' && parsed.message) ||
            (typeof parsed?.detail === 'string' && parsed.detail) ||
            `Request failed with status ${res.status}`;
          throw new ApiError(res.status, code, message, parsed ?? undefined);
        }

        return (parsed ?? undefined) as T;
      } catch (err) {
        clearTimeout(timeoutHandle);
        lastError = err;
        if (err instanceof ApiError) {
          throw err;
        }
        if (attempt < totalAttempts - 1) {
          await sleep(200 * 2 ** attempt + Math.floor(Math.random() * 100));
          continue;
        }
      }
    }

    throw lastError instanceof Error ? lastError : new Error('Network request failed');
  }

  // --- Library ---

  listLibraryItems(params: ListLibraryItemsParams = {}): Promise<LibraryItemListResponse> {
    const qs = new URLSearchParams();
    if (params.state) qs.set('state', params.state);
    if (params.source_type) qs.set('source_type', params.source_type);
    if (params.read_status) qs.set('read_status', params.read_status);
    if (typeof params.favorite === 'boolean') qs.set('favorite', String(params.favorite));
    if (params.tag) qs.set('tag', params.tag);
    if (params.sort) qs.set('sort', params.sort);
    if (params.q) qs.set('q', params.q);
    if (params.cursor) qs.set('cursor', params.cursor);
    if (params.limit) qs.set('limit', String(params.limit));
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    return this.request<LibraryItemListResponse>(`/v1/library/items${suffix}`);
  }

  getLibraryItem(itemId: string): Promise<LibraryItem> {
    return this.request<LibraryItem>(`/v1/library/items/${encodeURIComponent(itemId)}`);
  }

  getArticleContent(itemId: string): Promise<ArticleContentPayload> {
    return this.request<ArticleContentPayload>(
      `/v1/library/items/${encodeURIComponent(itemId)}/content`,
    );
  }

  importUrl(payload: ImportRequest, idempotencyKey?: string): Promise<ImportResponse> {
    return this.request<ImportResponse>('/v1/library/imports', {
      method: 'POST',
      body: payload,
      idempotencyKey: idempotencyKey ?? generateIdempotencyKey(),
    });
  }

  updateLibraryItem(itemId: string, payload: UpdateLibraryItemRequest): Promise<LibraryItem> {
    return this.request<LibraryItem>(`/v1/library/items/${encodeURIComponent(itemId)}`, {
      method: 'PATCH',
      body: payload,
    });
  }

  deleteLibraryItem(itemId: string): Promise<void> {
    return this.request<void>(`/v1/library/items/${encodeURIComponent(itemId)}`, {
      method: 'DELETE',
    });
  }

  listTags(): Promise<LibraryTagsResponse> {
    return this.request<LibraryTagsResponse>('/v1/library/tags');
  }

  bulkUpdateLibraryItems(payload: BulkLibraryActionRequest): Promise<BulkLibraryActionResponse> {
    return this.request<BulkLibraryActionResponse>('/v1/library/items/bulk', {
      method: 'POST',
      body: payload,
      retryable: false,
    });
  }

  reextractLibraryItem(itemId: string): Promise<{ library_item?: LibraryItem }> {
    return this.request<{ library_item?: LibraryItem }>(
      `/v1/library/items/${encodeURIComponent(itemId)}/reextract`,
      {
        method: 'POST',
        body: {},
        retryable: false,
      },
    );
  }

  updateReadingProgress(
    itemId: string,
    payload: ReadingProgressUpdateRequest,
  ): Promise<ReadingProgressUpdateResponse> {
    return this.request<ReadingProgressUpdateResponse>(
      `/v1/reader-audio/library/items/${encodeURIComponent(itemId)}/progress`,
      {
        method: 'PATCH',
        body: payload,
        retryable: false,
      },
    );
  }

  // --- Full-Text Search ---

  searchLibrary(params: {
    q: string;
    scope?: SyncSearchScope;
    state?: LibraryState;
    limit?: number;
    offset?: number;
  }): Promise<SyncSearchResponse> {
    const qs = new URLSearchParams();
    qs.set('q', params.q);
    if (params.scope) qs.set('scope', params.scope);
    if (params.state) qs.set('state', params.state);
    if (params.limit) qs.set('limit', String(params.limit));
    if (typeof params.offset === 'number' && params.offset > 0) {
      qs.set('offset', String(params.offset));
    }
    return this.request<SyncSearchResponse>(`/v1/sync/search?${qs.toString()}`);
  }

  // --- Annotations & Notebook ---

  listItemAnnotations(itemId: string): Promise<AnnotationListResponse> {
    return this.request<AnnotationListResponse>(
      `/v1/reader-audio/library/items/${encodeURIComponent(itemId)}/annotations`,
    );
  }

  createItemAnnotation(
    itemId: string,
    payload: AnnotationCreateRequest,
    idempotencyKey?: string,
  ): Promise<Annotation> {
    return this.request<Annotation>(
      `/v1/reader-audio/library/items/${encodeURIComponent(itemId)}/annotations`,
      {
        method: 'POST',
        body: payload,
        idempotencyKey: idempotencyKey ?? generateIdempotencyKey(),
      },
    );
  }

  updateItemAnnotation(
    itemId: string,
    annotationId: string,
    payload: AnnotationUpdateRequest,
  ): Promise<Annotation> {
    return this.request<Annotation>(
      `/v1/reader-audio/library/items/${encodeURIComponent(itemId)}/annotations/${encodeURIComponent(annotationId)}`,
      {
        method: 'PATCH',
        body: payload,
      },
    );
  }

  deleteItemAnnotation(itemId: string, annotationId: string): Promise<void> {
    return this.request<void>(
      `/v1/reader-audio/library/items/${encodeURIComponent(itemId)}/annotations/${encodeURIComponent(annotationId)}`,
      {
        method: 'DELETE',
      },
    );
  }

  listNotebookAnnotations(params: { q?: string; tag?: string; cursor?: string } = {}): Promise<NotebookListResponse> {
    const qs = new URLSearchParams();
    if (params.q) qs.set('q', params.q);
    if (params.tag) qs.set('tag', params.tag);
    if (params.cursor) qs.set('cursor', params.cursor);
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    return this.request<NotebookListResponse>(`/v1/reader-audio/notebook/annotations${suffix}`);
  }

  /**
   * Paginate through `/v1/reader-audio/notebook/annotations` following `next_cursor`
   * up to `maxPages` (default 10) with cycle protection so counts and lists do not
   * silently truncate at the backend's 20-item page size.
   */
  async listAllNotebookAnnotations(
    params: { q?: string; tag?: string; maxPages?: number } = {},
  ): Promise<NotebookListResponse> {
    const maxPages = Math.max(1, params.maxPages ?? 10);
    const allItems: NotebookListResponse['items'] = [];
    const seenCursors = new Set<string>();
    let cursor: string | undefined;
    let lastNextCursor: string | null = null;

    for (let page = 0; page < maxPages; page += 1) {
      const res = await this.listNotebookAnnotations({
        q: params.q,
        tag: params.tag,
        cursor,
      });
      if (Array.isArray(res?.items)) {
        allItems.push(...res.items);
      }
      const next = res?.next_cursor || null;
      lastNextCursor = next;
      if (!next || seenCursors.has(next)) {
        lastNextCursor = null;
        break;
      }
      seenCursors.add(next);
      cursor = next;
    }

    return { items: allItems, next_cursor: lastNextCursor };
  }

  // --- Feeds & Subscriptions ---

  listFeedSubscriptions(): Promise<FeedSubscriptionListResponse> {
    return this.request<FeedSubscriptionListResponse>('/v1/feeds/subscriptions');
  }

  subscribeFeed(feedUrl: string): Promise<FeedSubscription> {
    return this.request<FeedSubscription>('/v1/feeds/subscriptions', {
      method: 'POST',
      body: { feed_url: feedUrl },
      retryable: false,
    });
  }

  unsubscribeFeed(subscriptionId: string): Promise<void> {
    return this.request<void>(`/v1/feeds/subscriptions/${encodeURIComponent(subscriptionId)}`, {
      method: 'DELETE',
      retryable: false,
    });
  }

  listFeedSubscriptionArticles(
    subscriptionId: string,
    limit = 50,
  ): Promise<FeedSubscriptionArticlesResponse> {
    const qs = new URLSearchParams({ limit: String(limit) });
    return this.request<FeedSubscriptionArticlesResponse>(
      `/v1/feeds/subscriptions/${encodeURIComponent(subscriptionId)}/articles?${qs.toString()}`,
    );
  }

  getFeedDirectory(
    params: { langs?: string; category?: string; q?: string; limit?: number } = {},
  ): Promise<FeedDirectoryResponse> {
    const qs = new URLSearchParams();
    if (params.langs) qs.set('langs', params.langs);
    if (params.category) qs.set('category', params.category);
    if (params.q) qs.set('q', params.q);
    if (params.limit) qs.set('limit', String(params.limit));
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    return this.request<FeedDirectoryResponse>(`/v1/feeds/directory${suffix}`);
  }

  resolveFeed(input: string, langs?: string[]): Promise<FeedResolveResponse> {
    return this.request<FeedResolveResponse>('/v1/feeds/resolve', {
      method: 'POST',
      body: langs && langs.length > 0 ? { input, langs } : { input },
      retryable: false,
    });
  }

  getNewsletterAlias(): Promise<NewsletterAlias> {
    return this.request<NewsletterAlias>('/v1/extended/newsletters/alias');
  }

  // --- Discover ---

  getDiscoverFeed(): Promise<DiscoverFeedResponse> {
    return this.request<DiscoverFeedResponse>('/v1/discover/feed');
  }

  extractArticlePreview(url: string): Promise<WebExtractResponse> {
    return this.request<WebExtractResponse>('/v1/extract', {
      method: 'POST',
      body: { url, context: 'discover' },
      retryable: false,
    });
  }

  // --- Pure OAuth 2.0 Extension Authorization ---

  authorizeExtensionOAuth(payload: OAuthAuthorizeRequest): Promise<OAuthAuthorizeResponse> {
    return this.request<OAuthAuthorizeResponse>('/v1/extended/extensions/oauth/authorize', {
      method: 'POST',
      body: payload,
      retryable: false,
    });
  }
}
