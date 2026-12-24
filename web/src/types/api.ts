export type SourceType =
  | 'web'
  | 'x_post'
  | 'x_article'
  | 'wechat'
  | 'youtube'
  | 'podcast'
  | 'pdf'
  | 'epub';

export type LibraryState = 'inbox' | 'queue' | 'archive';

export type SavedVia =
  | 'manual'
  | 'share_extension'
  | 'authorized_web'
  | 'rss'
  | 'file_import'
  | 'browser_extension'
  | 'newsletter_forwarding';

export type ImportStatus = 'queued' | 'processing' | 'ready' | 'fallback' | 'failed';

export type AccessState =
  | 'public_full'
  | 'metadata_only'
  | 'authorized_full'
  | 'paywall_preview'
  | 'partial_extraction'
  | 'fetch_failed'
  | 'unsupported_format';

export type ReadStatus = 'unread' | 'in_progress' | 'read';

export type LibrarySort = 'manual' | 'date_added' | 'length' | 'publish_date';

export type BlockType =
  | 'heading'
  | 'paragraph'
  | 'blockquote'
  | 'list_item'
  | 'code'
  | 'table'
  | 'formula'
  | 'image'
  | 'cover'
  | 'video'
  | 'tweet'
  | 'divider';

export type RichSpanKind = 'bold' | 'italic' | 'code' | 'strike' | 'link';

export interface RichSpan {
  start: number;
  end: number;
  kind: RichSpanKind;
  href?: string | null;
}

export interface ContentBlock {
  locator_id: string;
  position: number;
  block_type: BlockType;
  level?: number | null;
  plain_text: string;
  media_ref?: string | null;
  rich_spans?: RichSpan[];
}

export interface ArticleSummary {
  id: string;
  source_type: SourceType;
  canonical_url: string;
  source_domain: string;
  title: string;
  authors: string[];
  published_at?: string | null;
  detected_language: string;
  access_state: AccessState;
  fallback_reason?: string | null;
  word_count: number;
  duration_seconds?: number | null;
  content_version: number;
}

export interface LibraryItem {
  id: string;
  article_id: string;
  state: LibraryState;
  queue_order: number;
  is_pinned: boolean;
  is_favorite: boolean;
  tags: string[];
  note: string;
  progress_locator_id?: string | null;
  progress_ratio: number;
  is_completed: boolean;
  read_revision: number;
  saved_via: SavedVia;
  import_status: ImportStatus;
  saved_at: string;
  article: ArticleSummary;
  /** Optional highlight count hydrated from notebook/summary */
  highlight_count?: number;
}

export interface LibraryItemListResponse {
  items: LibraryItem[];
  next_cursor?: string | null;
}

export interface LibraryTagCount {
  name: string;
  count: number;
}

export interface LibraryTagsResponse {
  tags: LibraryTagCount[];
}

export interface ArticleContentPayload {
  schema_version: 1;
  article_id: string;
  content_version: number;
  detected_language: string;
  blocks: ContentBlock[];
  content_format?: string | null;
  markdown_body?: string | null;
  content_sha256?: string | null;
  sidecar?: {
    locator_aliases?: Record<string, string>;
    blocks?: Array<{
      locator_id: string;
      caption?: string | null;
      alt?: string | null;
      media_meta?: Record<string, unknown> | null;
    }>;
  } | null;
}

export type AnnotationKind = 'highlight' | 'note' | 'bookmark';
export type HighlightColor = 'yellow' | 'blue' | 'green' | 'pink' | 'purple';
export type ViewMode = 'original' | 'translated' | 'bilingual';
export type HighlightTrack = 'original' | 'translation';
export type PresentationStyle = 'highlight' | 'underline';
export type SourceContext = 'reader' | 'web';

export interface TextQuoteSelector {
  type: 'TextQuoteSelector';
  exact: string;
  prefix?: string;
  suffix?: string;
  start_pos?: number;
  end_pos?: number;
  page_url?: string;
}

export interface Annotation {
  id: string;
  library_item_id: string;
  article_id: string;
  content_version: number;
  kind: AnnotationKind;
  start_locator_id: string;
  end_locator_id: string;
  start_offset: number;
  end_offset: number;
  quoted_text: string;
  note_body: string;
  color: HighlightColor;
  view_language: string;
  view_mode: ViewMode;
  prefix_context?: string;
  suffix_context?: string;
  track?: HighlightTrack;
  presentation_style?: PresentationStyle;
  source_context?: SourceContext;
  web_selector?: TextQuoteSelector | Record<string, unknown> | null;
  created_at: string;
  updated_at: string;
}

export interface AnnotationCreateRequest {
  id: string;
  kind: AnnotationKind;
  content_version: number;
  start_locator_id: string;
  end_locator_id: string;
  start_offset: number;
  end_offset: number;
  quoted_text: string;
  note_body?: string;
  color: HighlightColor;
  view_language: string;
  view_mode: ViewMode;
  prefix_context?: string;
  suffix_context?: string;
  track?: HighlightTrack;
  presentation_style?: PresentationStyle;
  source_context?: SourceContext;
  web_selector?: TextQuoteSelector | null;
}

export interface AnnotationUpdateRequest {
  note_body?: string;
  color?: HighlightColor;
  presentation_style?: PresentationStyle;
}

export interface AnnotationListResponse {
  items: Annotation[];
}

export interface NotebookEntry {
  annotation: Annotation;
  article_title: string;
  source_domain: string;
  article_url?: string | null;
  article_domain?: string | null;
  tags: string[];
}

export interface NotebookListResponse {
  items: NotebookEntry[];
  next_cursor?: string | null;
}

export interface ImportRequest {
  url: string;
  saved_via: 'manual' | 'share_extension' | 'authorized_web';
  tags?: string[];
  note?: string;
}

export interface ImportResponse {
  deduplicated: boolean;
  import_job_id?: string | null;
  library_item: LibraryItem;
}

export interface UpdateLibraryItemRequest {
  state?: LibraryState;
  is_pinned?: boolean;
  is_favorite?: boolean;
  tags?: string[];
  note?: string;
  progress_locator_id?: string;
  progress_ratio?: number;
  read_action?: 'mark_read' | 'mark_unread';
  read_revision?: number;
}

export interface FeedSubscription {
  id: string;
  feed_url: string;
  title: string;
  status: 'active' | 'paused' | 'error';
  last_error_code?: string | null;
  feed_source_id?: string | null;
  site_url?: string | null;
  route_kind?: 'direct' | 'rsshub' | null;
  poll_cadence_tier?: 'free' | 'pro' | null;
  poll_interval_minutes?: number | null;
  last_polled_at?: string | null;
  next_poll_at?: string | null;
  consecutive_failures?: number;
}

export interface FeedSubscriptionListResponse {
  subscriptions: FeedSubscription[];
  subscription_limit?: number | null;
}

export interface FeedSubscriptionArticle {
  article: ArticleSummary;
  feed_source_id: string;
  published_at?: string | null;
  discovered_at: string;
  library_item_id?: string | null;
  state?: LibraryState | null;
  import_status?: ImportStatus | null;
  saved_at?: string | null;
  is_completed?: boolean | null;
}

export interface FeedSubscriptionArticlesResponse {
  subscription_id: string;
  feed_source_id: string;
  feed_url: string;
  title: string;
  articles: FeedSubscriptionArticle[];
}

export interface FeedDirectoryItem {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url?: string | null;
  site_url: string;
  site_domain: string;
  language: string;
  categories: string[];
  source_kind: string;
  transport: string;
  icon_url?: string | null;
  featured_rank?: number;
  subscriber_count?: number | null;
  recent_posts_7d?: number | null;
  last_published_at?: string | null;
}

export interface FeedDirectoryResponse {
  contract_version: number;
  available_categories: string[];
  items: FeedDirectoryItem[];
  writers: FeedDirectoryItem[];
  generated_at: string;
}

export interface FeedResolveCandidate {
  id: string;
  title: string;
  subtitle: string;
  feed_url: string;
  fallback_feed_url?: string | null;
  site_url: string;
  site_domain: string;
  language?: string | null;
  categories: string[];
  source_kind: string;
  transport: string;
  icon_url?: string | null;
  discovered_via: string;
}

export interface FeedResolveResponse {
  contract_version: number;
  query_kind: 'rsshub' | 'url' | 'keyword';
  candidates: FeedResolveCandidate[];
}

export type SyncSearchScope = 'all' | 'articles' | 'highlights' | 'notes';
export type SyncSearchHitType = 'article' | 'transcript' | 'highlight' | 'note';

export interface SyncSearchHit {
  hit_type: SyncSearchHitType;
  library_item_id: string;
  article_id: string;
  locator_id?: string | null;
  title: string;
  authors: string[];
  state: LibraryState;
  snippet: string;
  score: number;
}

export interface SyncSearchResponse {
  query: string;
  total: number;
  hits: SyncSearchHit[];
}

export interface BulkLibraryActionRequest {
  action: 'archive' | 'queue' | 'delete' | 'add_tags' | 'remove_tags';
  item_ids: string[];
  tags?: string[];
}

export interface BulkLibraryActionResponse {
  updated_count: number;
}

export interface ReadingProgressUpdateRequest {
  progress_locator_id: string;
  progress_ratio: number;
  read_revision?: number;
}

export interface ReadingProgressUpdateResponse {
  progress_locator_id: string;
  progress_ratio: number;
  read_revision: number;
  is_completed: boolean;
  updated_at: string;
}

export interface NewsletterAlias {
  id: string;
  address: string;
  status: 'active' | 'rotated' | 'disabled';
  blocked_senders: string[];
  forward_confirmations: boolean;
  created_at: string;
}

export interface DiscoverAuthor {
  name: string;
  slug: string;
  author_id?: string | null;
  avatar_url?: string | null;
}

export interface DiscoverCard {
  id?: string;
  catalog_item_id: string;
  article_id: string;
  canonical_url: string;
  url?: string;
  title: string;
  summary: string;
  translated_title?: string | null;
  translated_summary?: string | null;
  authors: DiscoverAuthor[];
  author_name?: string;
  source_name: string;
  source_domain: string;
  publisher_site_name?: string | null;
  publisher_icon_url?: string | null;
  publisher_logo_url?: string | null;
  cover_image_url?: string | null;
  cover_image_width?: number | null;
  cover_image_height?: number | null;
  cover_image_aspect_ratio?: number | null;
  detected_language: string;
  topics: string[];
  reading_time_minutes: number;
  published_at?: string | null;
  content_kind: string;
  reason: {
    reason_type: string;
    label: string;
    is_external_signal: boolean;
  };
  is_saved: boolean;
}

export interface WebExtractResponse {
  title: string;
  authors: string[];
  site_name?: string | null;
  summary?: string;
  hero_image_url?: string | null;
  published_at?: string | null;
  estimated_reading_minutes?: number;
  content_format?: string;
  markdown_body?: string;
  sidecar?: ArticleContentPayload['sidecar'];
  blocks: ContentBlock[];
  access_state?: AccessState | 'paywall_direct';
  fallback_reason?: string | null;
  canonical_url?: string;
}

export interface DiscoverSection {
  section_key: string;
  title: string;
  subtitle?: string | null;
  layout: 'carousel_hero' | 'carousel_standard' | 'carousel_compact';
  has_more: boolean;
  cards: DiscoverCard[];
}

export interface DiscoverFeedResponse {
  personalization_state: string;
  generated_at: string;
  sections: DiscoverSection[];
}

export interface OAuthAuthorizeRequest {
  client_id: 'readerpod-chromium';
  redirect_uri: string;
  code_challenge: string;
  code_challenge_method: 'S256';
  scopes: string[];
  browser?: 'chrome';
  label?: string;
}

export interface OAuthAuthorizeResponse {
  code: string;
  expires_in: number;
  scopes: string[];
}
