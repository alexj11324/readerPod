export type ItemState = 'queue' | 'archive' | 'inbox';
export type CaptureMode = 'url_only' | 'authorized_dom';
export type HighlightColor = 'yellow' | 'blue' | 'green' | 'pink';

export interface AuthTokenInfo {
  id: string;
  browser: string;
  label: string;
  scopes: string[];
  last_used_at?: string | null;
  created_at: string;
}

export interface StoredAuthSession {
  access_token: string;
  scopes: string[];
  token_info: AuthTokenInfo | null;
  user_email: string;
  connected_at: number;
}

export interface PendingOAuthState {
  state: string;
  code_verifier: string;
  redirect_uri: string;
  created_at: number;
}

export interface OAuthCallbackMessage {
  type: 'READERPOD_OAUTH_CALLBACK';
  code: string;
  state: string;
}

export interface OAuthTokenResponse {
  access_token: string;
  token_type: string;
  scopes?: string[];
  token_info?: AuthTokenInfo | null;
  user?: {
    email?: string | null;
  };
  user_email?: string | null;
}

export interface ExtensionMeResponse {
  token_info: AuthTokenInfo;
  user?: {
    email?: string | null;
  };
  user_email?: string | null;
}

export interface ExtensionImportRequest {
  url: string;
  capture_mode: CaptureMode;
  page_title?: string | null;
  dom_html?: string | null;
  tags?: string[];
  note?: string;
  state?: 'queue' | 'archive';
}

export interface ExtensionImportResponse {
  library_item_id: string;
  article_id: string;
  import_status: 'queued' | 'processing' | 'ready' | 'fallback' | 'failed';
  visibility_zone: 'public' | 'private';
  state?: ItemState;
  deduplicated?: boolean;
}

export interface ExtensionItemUpdateRequest {
  tags?: string[];
  note?: string;
  state?: 'queue' | 'archive';
}

export interface ExtensionItemUpdateResponse {
  library_item_id: string;
  article_id: string;
  state: ItemState;
  tags: string[];
  note: string;
  updated_at: string;
}

export interface TextQuoteWebSelector {
  type: 'TextQuoteSelector';
  exact: string;
  prefix: string;
  suffix: string;
  start_pos: number;
  end_pos: number;
  page_url: string;
}

export interface ExtensionHighlight {
  id: string;
  library_item_id?: string;
  article_id?: string;
  quoted_text: string;
  prefix_context?: string;
  suffix_context?: string;
  note_body: string;
  color: string;
  start_locator_id?: string;
  end_locator_id?: string;
  start_offset?: number;
  end_offset?: number;
  source_context?: 'reader' | 'web';
  web_selector?: TextQuoteWebSelector | Record<string, unknown> | null;
  created_at?: string;
  updated_at?: string;
}

export interface ExtensionLookupResponse {
  saved: boolean;
  normalized_url: string;
  library_item_id: string | null;
  article_id: string | null;
  state: ItemState | null;
  tags: string[];
  note: string;
  highlights: ExtensionHighlight[];
}

export interface CreateHighlightRequest {
  url: string;
  page_title?: string | null;
  library_item_id?: string | null;
  quoted_text: string;
  prefix_context?: string;
  suffix_context?: string;
  note_body?: string;
  color?: HighlightColor;
  web_selector?: TextQuoteWebSelector;
}

export interface CreateHighlightResponse {
  highlight: ExtensionHighlight;
  library_item_id: string;
  article_id: string;
}

export interface UpdateHighlightRequest {
  note_body?: string;
  color?: HighlightColor;
}

export interface CachedLookup {
  normalized_url: string;
  library_item_id: string | null;
  article_id: string | null;
  state: ItemState | null;
  visibility_zone?: 'public' | 'private';
  tags: string[];
  note: string;
  highlights: ExtensionHighlight[];
  updated_at: number;
}

export type RetryQueuePayload =
  | {
      kind: 'import';
      body: ExtensionImportRequest;
    }
  | {
      kind: 'item_update';
      libraryItemId: string;
      body: ExtensionItemUpdateRequest;
    }
  | {
      kind: 'highlight_create';
      body: CreateHighlightRequest;
    }
  | {
      kind: 'highlight_update';
      highlightId: string;
      body: UpdateHighlightRequest;
    }
  | {
      kind: 'highlight_delete';
      highlightId: string;
    };

export interface RetryQueueItem {
  id: string;
  idempotencyKey: string;
  payload: RetryQueuePayload;
  attempts: number;
  nextAttemptAt: number;
  createdAt: number;
}

export interface SaveAndLookupResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
  normalizedUrl: string;
  libraryItemId: string | null;
  articleId: string | null;
  importStatus?: ExtensionImportResponse['import_status'];
  visibilityZone: 'public' | 'private';
  state: ItemState;
  deduplicated: boolean;
  tags: string[];
  note: string;
  highlights: ExtensionHighlight[];
  readerUrl: string | null;
}

export interface DomCaptureMetadata {
  title: string;
  canonicalUrl: string | null;
  description: string | null;
  author: string | null;
  publishedTime: string | null;
  imageUrl: string | null;
  baseUri: string;
  isSpaNavigation: boolean;
}

export interface DomCaptureResult {
  html: string;
  byteLength: number;
  truncated: boolean;
  metadata: DomCaptureMetadata;
}
