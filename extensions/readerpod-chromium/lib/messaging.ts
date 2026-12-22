import { defineExtensionMessaging } from '@webext-core/messaging';
import type {
  CreateHighlightRequest,
  ExtensionHighlight,
  SaveAndLookupResult,
} from './types';

export interface AuthStatusResult {
  authenticated: boolean;
  userEmail: string | null;
  scopes: string[];
  pendingRetries: number;
}

export interface TabHighlighterState {
  highlighterMode: boolean;
  autoRestore: boolean;
  hasOptionalHostPermission: boolean;
}

export interface UpdateItemResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
  libraryItemId?: string | null;
  state?: 'queue' | 'archive' | 'inbox';
  tags?: string[];
  note?: string;
  visibilityZone?: 'public' | 'private';
}

export interface CaptureDomActionResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
  libraryItemId?: string | null;
  articleId?: string | null;
  visibilityZone?: 'public' | 'private';
  byteLength?: number;
  truncated?: boolean;
  readerUrl?: string | null;
}

export interface CreateHighlightResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
  highlight?: ExtensionHighlight;
  libraryItemId?: string;
  articleId?: string;
}

export interface UpdateHighlightResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
  highlight?: ExtensionHighlight;
}

export interface DeleteHighlightResult {
  ok: boolean;
  authExpired?: boolean;
  queued?: boolean;
  error?: string;
}

export interface RestoreHighlightsResult {
  ok: boolean;
  authenticated: boolean;
  highlights: ExtensionHighlight[];
  libraryItemId: string | null;
  highlighterMode: boolean;
}

export interface ProtocolMap {
  getAuthStatus(): AuthStatusResult;
  startOAuthSignIn(): { ok: boolean; authorizeUrl?: string; error?: string };
  signOut(): { ok: boolean };
  saveAndLookupCurrentPage(data: {
    tabId?: number;
    url: string;
    title?: string;
  }): SaveAndLookupResult;
  updateSavedItem(data: {
    libraryItemId?: string | null;
    url: string;
    title?: string;
    tags?: string[];
    note?: string;
    state?: 'queue' | 'archive';
  }): UpdateItemResult;
  captureAuthorizedDom(data: {
    tabId: number;
    url: string;
    title?: string;
    tags?: string[];
    note?: string;
    state?: 'queue' | 'archive';
  }): CaptureDomActionResult;
  getTabHighlighterState(data: { tabId: number }): TabHighlighterState;
  setTabHighlighterMode(data: {
    tabId: number;
    enabled: boolean;
  }): { ok: boolean; enabled: boolean; error?: string };
  setAutoRestoreEnabled(data: {
    enabled: boolean;
    tabId?: number;
  }): { ok: boolean; enabled: boolean; error?: string };
  createHighlight(data: CreateHighlightRequest): CreateHighlightResult;
  updateHighlight(data: {
    highlightId: string;
    note_body?: string;
    color?: 'yellow' | 'blue' | 'green' | 'pink';
    url?: string;
  }): UpdateHighlightResult;
  deleteHighlight(data: {
    highlightId: string;
    url?: string;
  }): DeleteHighlightResult;
  restoreHighlightsForPage(data: { url: string }): RestoreHighlightsResult;
}

export const { sendMessage, onMessage } = defineExtensionMessaging<ProtocolMap>();
