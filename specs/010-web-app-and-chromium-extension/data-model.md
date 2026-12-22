# Data Model: First-Party Web App, Chromium MV3 Extension, Pure OAuth 2.0 PKCE & Open-Web/In-Article Highlighting

**Feature**: `010-web-app-and-chromium-extension` | **Date**: 2026-12-22 | **Spec**: [spec.md](spec.md)

---

## 1. Entity Relationship Overview

```text
UserProfile (1)
  ├──< (N) ExtensionOAuthCode           [NEW — Zone B, 120s single-use PKCE S256 code]
  │          └──(atomic consume)──> BrowserExtensionToken [EXTENDED — scoped rp_ext_*]
  ├──< (N) LibraryItem                  [EXTENDED — saved_via: browser_extension, newsletter_forwarding]
  │          └──> CanonicalArticle      [Zone A public OR Zone C private/<user_id>/...]
  ├──< (N) audio.Highlight              [UNIFIED CANONICAL TABLE — library_annotation, ADR-0047 + W3C]
  │          └──< (N) audio.AnnotationNote
  ├──< (N) SyncCursor                   [EXTENDED — platform: ios | ipados | web]
  └──< (N) SyncChangeLog                [APPENDED on extension imports + unified Highlight CRUD]
```

---

## 2. New Postgres Entity (Zone B)

### `ExtensionOAuthCode` (`accounts_extension_oauth_code` — `backend/apps/extended/models.py`)

Single-use RFC 7636 PKCE (`S256`) authorization code minted only for an admitted existing `UserProfile` (`ADR-0307`) and exchanged atomically for a revocable `BrowserExtensionToken`.

| Field | Type | Constraints | Notes |
| :--- | :--- | :--- | :--- |
| `id` | `UUID` | PK | Default `uuid4` |
| `user_id` | `UUID` | FK -> `UserProfile`, NOT NULL, INDEX | Strict Zone B owner (`on_delete=CASCADE`) |
| `code_hash` | `CHAR(64)` | UNIQUE, NOT NULL | `SHA-256` hex digest of opaque `rp_code_<32B urlsafe>` (plaintext never stored) |
| `client_id` | `VARCHAR(64)` | NOT NULL | Allowlisted `"readerpod-chromium"` |
| `browser` | `VARCHAR(16)` | NOT NULL, Default `"chrome"` | Chromium target label (`chrome` / `safari` / `firefox` enum compatibility) |
| `label` | `VARCHAR(128)` | NOT NULL, Default `"ReaderPod Browser Extension"` | Browser-neutral device/extension label copied to issued `BrowserExtensionToken` |
| `scopes` | `JSONB` | NOT NULL, Default `[]` | Validated non-empty subset of `["import:write", "highlights:read", "highlights:write"]` |
| `code_challenge` | `VARCHAR(128)` | NOT NULL | Base64url-encoded SHA-256 PKCE challenge (43–128 chars) |
| `code_challenge_method` | `VARCHAR(16)` | NOT NULL, Default `"S256"` | Strictly `"S256"` (`plain` is rejected) |
| `redirect_uri` | `VARCHAR(512)` | NOT NULL | Strictly environment-isolated exact callback URI (`READERPOD_ENVIRONMENT`: Production `https://app.getreaderpod.app/oauth/callback` / `https://getreaderpod.app/oauth/callback`; Staging exact `https://readerpod-web-staging.orvilo-preview.workers.dev/oauth/callback` + optional exact non-wildcard HTTPS `READERPOD_EXTENSION_ALLOWED_CALLBACK_ORIGINS`; Loopback ONLY when `DEBUG=True`). Zero `*.workers.dev` wildcards; zero cross-environment allowance. |
| `expires_at` | `TIMESTAMPTZ` | NOT NULL, INDEX | `created_at + 120 seconds` |
| `consumed_at` | `TIMESTAMPTZ` | NULL | Set atomically inside `transaction.atomic()` + `select_for_update()`; any retry fails closed (`400 invalid_grant`) |
| `created_at` | `TIMESTAMPTZ` | NOT NULL | `auto_now_add=True` |

**Erasure Requirement**: Registered in `_purge_extended_app_rows_if_present` (`backend/apps/sync/service.py`) so account deletion immediately removes all pending or consumed OAuth code rows.

### Issue `#961` First-Party Web Account Admission (`ProductAccountGate` State Contract)

Both authenticated Web App library routes and `/oauth/authorize` verify owner readiness before invoking product or OAuth endpoints:
1. `GET /v1/users/me/onboarding` (`ClerkBearerAuth`, `Cache-Control: private, no-store`, `Vary: Authorization`):
   - `200 { required: boolean }` -> owner exists and is admitted; proceed immediately.
   - `401` (`sign_in_required`) -> authenticated Clerk identity has not completed ReaderPod account setup; present explicit user-confirmed setup screen.
2. `POST /v1/users/session/initialize` (`ClerkEnrollmentIdentityAuth`, body `{}`):
   - Client verifies `200`, `Cache-Control: private, no-store`, `Vary: Authorization`, and `{ policy: "readerpod-account-v1", ready: true }` before unlocking library routes or `/oauth/authorize` consent.

---

## 3. Expand-Contract Extensions to Existing Postgres Entities

### 3.1 `LibraryItem` (`library_item` — `backend/apps/library/models.py`)

Backward-compatible expand migration on `LibraryItem.SavedVia`:
- Existing values preserved: `manual`, `share_extension`, `authorized_web`, `rss`.
- New values added:
  - `browser_extension` (`"Browser Extension"`)
  - `newsletter_forwarding` (`"Newsletter Forwarding"`)
- `SavedViaLiteral` in `backend/apps/library/api.py` updated to match so `GET /v1/library/items`, `GET /v1/library/items/{id}`, and `PATCH /v1/library/items/{id}` never raise Pydantic validation `500` on extension-saved items.

### 3.2 `BrowserExtensionToken` (`accounts_browser_extension_token` — `backend/apps/extended/models.py`)

No destructive schema changes required; existing JSONB `scopes` column expands semantics:
- Supported least-privilege scopes:
  - `import:write` — required for `POST /v1/extended/extensions/imports` and `PATCH /v1/extended/extensions/items/{item_id}`
  - `highlights:read` — required for `GET /v1/extended/extensions/lookup`, `GET /v1/extended/extensions/highlights`
  - `highlights:write` — required for `POST /v1/extended/extensions/highlights`, `PATCH /v1/extended/extensions/highlights/{id}`, `DELETE /v1/extended/extensions/highlights/{id}`
- Revocation: `POST /v1/extended/extensions/oauth/revoke` sets `revoked_at = now()`; `authenticate_browser_extension_token` checks `revoked_at__isnull=True` and `active_product_profile(user.clerk_user_id)` on every request.

### 3.3 Unified Canonical Highlight Table — `audio.Highlight` (`library_annotation` — `backend/apps/audio/models.py`)

**Unification Decision**: Consolidate all cross-surface highlights (Chromium Open-Web, Web App Reader, iOS/iPadOS Reader, MCP) onto `library_annotation` (`audio.Highlight`), deprecating disconnected `sync_highlight` (`sync.Highlight`) as a separate write sink.

Expand-contract columns added to `library_annotation` (all backward-compatible defaults / nullable constraints):

| Column | Type | Default / Constraint | Purpose & Alignment |
| :--- | :--- | :--- | :--- |
| `prefix_context` | `VARCHAR(128)` | Default `""`, NOT NULL | Preceding context around `quoted_text` (up to 64 UTF-16 code units captured; ≤128 chars stored; aligns with `ADR-0047` & W3C `TextQuoteSelector`) |
| `suffix_context` | `VARCHAR(128)` | Default `""`, NOT NULL | Following context around `quoted_text` (up to 64 UTF-16 code units captured; ≤128 chars stored) |
| `track` | `VARCHAR(16)` | Default `"original"`, `original \| translation` | `ADR-0047` track isolation (`original` vs `translation`) |
| `presentation_style` | `VARCHAR(16)` | Default `"highlight"`, `highlight \| underline` | `ADR-0047` 3-way visual style separation: plain highlight (4 colors: `yellow`, `blue`, `green`, `pink`, zero underline), explicit underline (solid colored underline, zero fill), and noted highlight (soft tint + dotted colored underline `text-decoration-style: dotted`) |
| `source_context` | `VARCHAR(16)` | Default `"reader"`, `reader \| web` | Distinguishes in-reader highlights (`reader`) from live open-web highlights (`web`) |
| `web_selector_json` | `JSONB` | Default `{}`, Blank allowed | Structured W3C Web Annotation selector payload for live webpage `CSS.highlights` restoration and unresolved fallback |
| `start_locator_id` / `end_locator_id` | `VARCHAR(48)` | Blank `""` allowed **ONLY** when `source_context == "web"` and unresolved | Existing `LOCATOR_ANY_RE` (`blk_v1_*`, `trn_v1_*`, `epub_v1_*`, `pdf_v1_*`) strictly enforced whenever `source_context == "reader"` or non-empty |

#### `web_selector_json` Schema (W3C Web Annotation Data Model)

```json
{
  "type": "TextQuoteSelector",
  "exact": "highlighted passage text",
  "prefix": "up to 64 UTF-16 units immediately before quote",
  "suffix": "up to 64 UTF-16 units immediately after quote",
  "position": {
    "type": "TextPositionSelector",
    "start": 1420,
    "end": 1485
  },
  "page_url": "https://example.com/articles/longform-essay"
}
```

#### Cross-Surface Anchoring & Fail-Closed Resolution Rules

1. **Open-Web -> Reader (`POST /v1/extended/extensions/highlights`)**:
   - Extension submits `quoted_text`, `prefix_context`, `suffix_context`, and `web_selector` (`source_context = "web"`).
   - If the URL is not yet in the user's library, backend auto-saves it into `queue` first.
   - Backend iterates canonical `markdown_v1` `blocks[]` and runs existing fail-closed `verify_text_quote_selector(plain_text, quote, prefix, suffix)` (`backend/apps/extraction/markdown_content.py`).
   - **Unique match**: populates `start_locator_id = end_locator_id = block.locator_id` and exact UTF-16 `(start_offset, end_offset)`.
   - **Zero or ambiguous matches (or article still extracting)**: fails closed with `start_locator_id = ""`, `end_locator_id = ""`, `start_offset = 0`, `end_offset = 0`, preserving `quoted_text`, `prefix_context`, `suffix_context`, and `web_selector_json` so the highlight renders cleanly in Web Reader / iOS Notebook with an `"Open Web"` pill (NEVER expands to whole paragraph).
2. **Reader -> Open-Web (`POST /v1/reader-audio/library/items/{item_id}/annotations`)**:
   - Web Reader computes exact UTF-16 `(start_offset, end_offset)` on `data-locator-id` blocks plus `prefix_context` and `suffix_context` (≤64 UTF-16 code units) and populates `web_selector` (`TextQuoteSelector`).
   - Chromium extension fetches `GET /v1/extended/extensions/lookup?url=...` and re-anchors both `source_context == "web"` and `source_context == "reader"` highlights onto the live webpage via `findTextQuoteRange` + `CSS.highlights`.

### 3.4 `SyncCursor` & `SyncChangeLog` (`backend/apps/sync/models.py`)

- `SyncCursor.Platform` (`sync_device.platform`) and `PlatformLiteral` (`backend/apps/sync/api.py`): add `WEB = "web", "Web"` alongside `ios` and `ipados`.
- `SyncChangeLog` emission added on:
  1. `POST /v1/extended/extensions/imports` and `PATCH /v1/extended/extensions/items/{item_id}` -> `entity_type = "library_item"`, `operation = "upsert"`.
  2. Unified `audio.Highlight` create / update (`POST` / `PATCH` from Web App or Extension) -> `entity_type = "highlight"`, `operation = "upsert"`, `payload_json` including `id`, `library_item_id`, `article_id`, `start_locator_id`, `end_locator_id`, `start_offset`, `end_offset`, `quoted_text`, `prefix_context`, `suffix_context`, `note_body`, `color`, `track`, `presentation_style`, `source_context`, `web_selector`, `view_language`, `content_version`, `updated_at`.
  3. Unified `audio.Highlight` soft-delete (`DELETE` from Web App or Extension) -> `entity_type = "highlight"`, `operation = "delete"`, `payload_json` including `id`, `library_item_id`, `deleted_at`.

---

## 4. Client Storage Models

### 4.1 Chromium MV3 Extension Storage (`extensions/readerpod-chromium/`)

| Storage Area | Access Level | Keys & Shape | Retention / Security Invariant |
| :--- | :--- | :--- | :--- |
| `chrome.storage.session` | `TRUSTED_CONTEXTS` (default) | `oauth_pending`: `{ state, code_verifier, redirect_uri, created_at }` | 10-minute TTL; deleted immediately upon callback verification (single-use); never exposed to content scripts |
| `chrome.storage.local` | Explicitly locked via `chrome.storage.local.setAccessLevel({ accessLevel: 'TRUSTED_CONTEXTS' })` at SW top level + `onInstalled` + `onStartup` | `auth_session`: `{ access_token, scopes, token_info, user_email }` | Wiped immediately on Sign Out (`POST /oauth/revoke`) or any `401` API response; untrusted content scripts can NEVER read it |
| `chrome.storage.local` | `TRUSTED_CONTEXTS` | `retry_queue`: `Array<{ idempotency_key, endpoint, method, body, created_at, attempts, next_retry_at }>` | Survives MV3 30s SW sleep; drained by `chrome.alarms`; cleared on sign-out / `401` / account switch |
| `chrome.storage.local` | `TRUSTED_CONTEXTS` | `prefs`: `{ auto_restore_highlights: boolean }` | Controls opt-in revisit highlight restoration (paired with `optional_host_permissions`) |
| `chrome.storage.session` | `TRUSTED_CONTEXTS` | `highlighter_mode_tabs`: `Record<tabId, boolean>` | Per-tab opt-in Highlighter Mode state (defaults to `false`) |

### 4.2 iOS `ReaderPodCore` Compatibility (`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`)

- Extend `SavedVia`:
  - `.manual = "manual"`
  - `.shareExtension = "share_extension"`
  - `.authorizedWeb = "authorized_web"`
  - `.rss = "rss"`
  - `.browserExtension = "browser_extension"` *(new)*
  - `.newsletterForwarding = "newsletter_forwarding"` *(new)*
  - Custom `init(from decoder:)` fallback so any unrecognized future server string decodes safely instead of throwing `DecodingError.dataCorrupted`.
- Field parity with existing iOS GRDB `v8_notebook_highlights` (`ADR-0047`):

| Postgres `library_annotation` | iOS GRDB `highlights` (`v8_notebook_highlights`) | Web App / OpenAPI JSON |
| :--- | :--- | :--- |
| `start_locator_id` / `end_locator_id` | `locator_id` | `start_locator_id`, `end_locator_id` |
| `start_offset` / `end_offset` (UTF-16) | `utf16_start` / `utf16_end` | `start_offset`, `end_offset` |
| `quoted_text` | `quote` | `quoted_text` |
| `prefix_context` / `suffix_context` | `prefix_context` / `suffix_context` | `prefix_context`, `suffix_context` |
| `note_body` | `note` | `note_body` |
| `color` | `color` | `color` |
| `track` (`original \| translation`) | `track` | `track` |
| `presentation_style` (`highlight \| underline`) | `presentation_style` | `presentation_style` |
| `content_version` / `view_language` | `content_version` / `view_language` | `content_version`, `view_language` |
| `source_context` / `web_selector_json` | Ignored gracefully by older decoders; preserved on sync | `source_context`, `web_selector` |

---

## 5. R2 Zone A / Zone C Storage & Cache Isolation

| Capture Mode / Surface | R2 Storage Prefix | Zone A Shared Cache | HTTP Cache-Control |
| :--- | :--- | :--- | :--- |
| Extension `url_only` / Web App `POST /v1/library/imports` (public URL) | `r2://public-catalog/...` (`visibility_zone = "public"`) | Eligible (subject to `ADR-0301` policy) | `private, no-store` on user library API response |
| Extension `authorized_dom` (explicit user click, sanitized ≤ 2 MB UTF-8) | `r2://private/<user_id>/<article_hash>/...` (`visibility_zone = "private"`) | **Strictly bypassed** (never read/written in Zone A) | `private, no-store` |
| All `/v1/extended/extensions/*`, `/v1/reader-audio/.../annotations`, `/v1/library/tags` | Zone B Postgres | Never cached at HTTP/CDN edge | `private, no-store` + `Vary: Origin, Authorization` |
