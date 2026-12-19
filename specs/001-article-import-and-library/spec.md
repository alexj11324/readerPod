# Feature Specification: Multi-Source Content Import & Unified Reading Library

**Feature Branch**: `001-article-import-and-library`

**Created**: 2026-12-06

**Last Updated**: 2026-12-17

**Status**: Reviewed (Aligned with Constitution v1.2.0 — Two-Layer Personal Knowledge Library Positioning, `Discover · Feeds · Queue · Search` IA, iOS Library PDF Support & Backward-Compatible `inbox|queue|archive` Wire States)

**Input**: Issue #1 Sections P0.2 ("内容导入、聚合与阅读库"), P0 Content Acquisition & Unified Import Pipeline ("内容获取供应商与统一导入管线"), and P0.5 Feeds/Queue Parity — Save web articles, DRM-free PDFs (in the iOS Library), X (Articles/Posts/Threads), WeChat Official Account articles, YouTube videos, and Apple/Spotify Podcasts via Share Extension, URL paste, or authorized browser import; extract canonical readable blocks and Transcript-First timestamped transcripts; organize across user-facing `Feeds` (subscription stream, wire state `inbox`), `Queue` (saved reading list, wire state `queue`), `Archive` (wire state `archive`), `Notebook` (highlights & notes), Favorites, and Tags with offline reading and full-text search; subscribe to RSS/authors; enforce paywall, security, and three-zone privacy isolation.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Save & Extract Web Articles with Graceful Access States (Priority: P1)

As a reader on iPhone or iPad, I want to save any web article via the system Share Extension, in-app URL paste, or authorized in-app browser capture — optionally adding tags or a quick note at save time — so that its title, author, source, publish date, clean body paragraphs, headings, quotes, code blocks, tables, lists, formulas, links, and images are extracted into a readable, offline-capable document with stable paragraph locators, without blocking the share sheet.

**Why this priority**: Saving and cleanly extracting real web articles is the foundational entrypoint for all downstream reading, cross-language translation, TTS, and Folio workflows.

**Independent Test**: Paste or share real publicly accessible English long-form articles (including Medium, Substack, blogs, and news sites) and paywalled URLs (NYT, WSJ, The Atlantic) on iPhone and iPad; verify clean structured block extraction with stable `locator_id` values, offline readability in Airplane Mode, idempotent duplicate URL handling, and accurate access-state handling (public full, paywall preview, partial extraction, or failed fetch fallback to original web page).

**Acceptance Scenarios**:

1. **Given** an authenticated user on iPhone or iPad with network connectivity, **When** they paste or share a valid public English long-form article URL (optionally attaching tags or a note), **Then** the share sheet dismisses immediately without blocking, ReaderPod creates a `Queue` item (backend/wire state `queue`) with visible async processing status, extracts canonical metadata and ordered content blocks (`locator_id`), caches the article locally for offline reading, and opens it cleanly in the reader.
2. **Given** the user saves the exact same canonical URL (with or without tracking query parameters) a second time, **When** the import completes, **Then** ReaderPod deduplicates the save idempotently, preserves existing highlights, notes, tags, and reading progress, and notifies the user the item is already in their library.
3. **Given** a URL behind a paywall, requiring login, returning only a preview, or failing extraction, **When** the user imports it, **Then** ReaderPod does NOT attempt paywall bypass or unauthorized access; it clearly classifies the item (`paywall_preview`, `partial_extraction`, or `fetch_failed`), displays a lock or warning indicator, and offers one-tap fallback to view the original website in an in-app browser or retry via lawful user-authorized capture.
4. **Given** a previously saved and extracted article, **When** the device goes completely offline (Airplane Mode), **Then** the user can still open, scroll, and read the full cached article and essential images without error.

---

### User Story 2 - Multi-Source P0 Import: X, WeChat, YouTube & Podcasts (Transcript-First) (Priority: P1)

As a reader consuming knowledge across social threads, Chinese long-form essays, tech lectures, and podcasts, I want to save URLs from X (Articles, Posts, Long Posts, Threads), WeChat Official Accounts, YouTube, Apple Podcasts, and Spotify Podcasts through the same unified import entrypoint so that I can read clean text or timestamped transcripts inside ReaderPod instead of juggling five apps.

**Why this priority**: Issue #1 elevates X, WeChat, YouTube, and Podcasts to P0 launch acceptance alongside web articles because modern reading spans articles, threads, and audio/video transcripts.

**Independent Test**: Share or paste real URLs from each P0 source type (an X Article/Thread with an outbound link, a WeChat Official Account article, a YouTube lecture with captions, and a public Apple Podcasts / Spotify Podcast episode); verify source-specific extraction, X outbound-link choice, Transcript-First resolution (cache -> existing subtitles / RSS transcript / authorized provider -> STT fallback only when lawfully permitted), original-vs-translated track distinction, and regression fixtures.

**Acceptance Scenarios**:

1. **Given** a user shares an X Post or Thread that contains an outbound article URL, **When** saving to ReaderPod, **Then** the user can choose to save the X Post/Thread itself or follow and save the linked external article.
2. **Given** a user saves a public WeChat Official Account article URL, **When** extraction finishes, **Then** ReaderPod preserves the full structured body, headings, and inline images while stripping unrelated boilerplate and footer noise.
3. **Given** a user saves a YouTube video or public Apple Podcasts / Spotify Podcast episode, **When** the import pipeline resolves its text, **Then** it follows **Transcript First, STT Fallback** — checking authorized cache first, then lawful existing subtitles, creator RSS transcripts, or authorized transcript providers before invoking speech-to-text on lawfully accessible audio — and produces a structured Transcript with timestamps, speaker labels (when available), source track provenance (manual vs. auto), and distinct original audio language vs. transcript language.
4. **Given** a video or podcast only has translated captions in another language, **When** ReaderPod ingests it, **Then** it MUST NOT mislabel the translated captions as an original-language transcript, and any punctuation or paragraph cleanup MUST preserve source meaning without rewriting.
5. **Given** a user shares from a native third-party app (such as X or Apple News) that only hands over a URL, **When** the Share Extension runs, **Then** ReaderPod relies solely on lawful URL/user-authorized ingestion and never assumes access to another app's private body content, cookies, or Apple News+ entitlements as publisher website subscriptions.

---

### User Story 3 - Unified Feeds, Queue, Archive, Triage & Search (Priority: P2)

As a reader managing dozens of saved items and subscriptions, I want a clean, vertically scrolling reading list separated into **`Feeds`** (unified subscription stream for RSS feeds, newsletters, and followed writers — backed by backward-compatible wire state `inbox`, with integrated subscription/source management), **`Queue`** (saved reading list for articles, PDFs, posts, videos, and podcasts — wire state `queue`), and **`Archive`** (finished/dismissed items — wire state `archive`, alongside `Notebook` for highlights & notes), with drag-to-reorder, pinning, filtering, bulk actions, undo, favorites, tags, reading progress, and native standalone **`Search`** tailored for both iPhone and iPad.

**Why this priority**: Separating the live subscription stream (`Feeds`) from the personal reading list (`Queue`) and finished reads (`Archive`) keeps reading calm and actionable while preserving the canonical `inbox` -> `queue` -> `archive` backend/wire state machine required by Discover, Translation, Audio, Folio, and Sync.

**Independent Test**: Triage items across `Feeds` (`inbox`), `Queue` (`queue`), and `Archive` (`archive`); reorder and pin items in `Queue`; filter `Queue` by format (Articles, PDFs, Audio/Transcripts), length, progress, source, and tags; perform bulk tag/archive/delete with undo; toggle compact vs. preview list styles; and run full-text searches offline and online across Discover, Feeds, Queue, Archive, PDFs, and Notebook (highlights & notes) on both iPhone (4-entrypoint primary navigation `Discover · Feeds · Queue · Search` with clean vertical lists) and iPad (multi-column split view with keyboard shortcuts).

**Acceptance Scenarios**:

1. **Given** a new item arriving from a subscribed RSS feed, newsletter, or followed author, **When** ingestion completes, **Then** it lands in `Feeds` (backend/wire state `inbox`, distinct from Discover recommendations), allowing swipe or menu triage to `Queue` (`queue`) or `Archive` (`archive`).
2. **Given** an item saved manually via URL paste, Share Extension, or iOS Library PDF import, **When** import succeeds, **Then** it lands directly in `Queue` (backend/wire state `queue`).
3. **Given** multiple items in `Queue`, **When** the user drags to reorder, pins an item, filters by format (Articles, PDFs, Audio/Transcripts), reading time, unread status, source, or tag, switches between compact and summary preview styles, or uses bulk select (tag, archive, delete) with undo, **Then** all list operations update immediately, persist offline, restore scroll position on return, and sync idempotently across devices without duplicating Discover's horizontal carousel layout.
4. **Given** items across `Feeds` (`inbox`), `Queue` (`queue`), `Archive` (`archive`), PDFs, and `Notebook` (highlights & notes) with tags and favorites, **When** the user uses native standalone `Search` by title, author, tag, highlight/note, or body keyword (online or offline for locally cached items), **Then** matching items appear with clear state indicators and resume at their saved `locator_id` progress.

---

### User Story 4 - Compliant RSS Subscriptions & Author Follows (Priority: P3)

As a reader following independent writers and publications, I want to subscribe to RSS/Atom feeds and follow authors inside ReaderPod — with subscription/source management integrated cleanly alongside the `Feeds` stream — so that new articles are incrementally fetched, deduplicated, and delivered to my `Feeds` (`inbox`), while allowing me to view author/publication pages, manage subscriptions, unsubscribe cleanly, and see clear health status when a feed fails.

**Why this priority**: RSS/Atom ingestion powers both the user's `Feeds` stream and the zero-user cold-start pipeline for Discover (`002-discover-and-cold-start`).

**Independent Test**: Subscribe to a valid public RSS/Atom feed, trigger scheduled/manual refresh, verify new entries land deduplicated in `Feeds` (`inbox`), simulate repeated 404/timeout feed errors and confirm non-blocking health reporting with backoff, then unsubscribe and verify polling stops while previously triaged `Queue`/`Archive` items remain intact.

**Acceptance Scenarios**:

1. **Given** a valid RSS or Atom feed URL, **When** the user subscribes, **Then** ReaderPod validates the feed, fetches recent entries incrementally, deduplicates by canonical URL/GUID, and delivers unseen items to `Feeds` (backend/wire state `inbox`).
2. **Given** a subscribed feed returns repeated HTTP 404/5xx errors or invalid XML, **When** scheduled refresh runs, **Then** ReaderPod applies backoff, surfaces a non-intrusive feed health warning in subscription management, and does not affect other feeds or offline reading.
3. **Given** a user unsubscribes from a feed, **When** unsubscription completes, **Then** future polling stops for that user while items already triaged to `Queue` or `Archive` (or containing highlights/notes) are always preserved.

---

### Edge Cases

- **Paywalled / Private URLs & Apple News+**: User shares a paywalled URL (e.g., NYT, WSJ, The Atlantic, paid Substack/Medium) or an Apple News+ link. System MUST NOT bypass paywalls, share credentials, rely on unauthorized private APIs, treat Apple News+ entitlement as a publisher web subscription, or expose any user-authorized full text into Zone A (public catalog).
- **URL Redirects & Tracking Parameters**: `utm_*`, `ref`, `fbclid`, shorteners, and HTTP 301/302 redirects resolve to a single canonical URL before deduplication; Apple Podcasts and Spotify Podcast links map cleanly to canonical show/episode identifiers and account for dynamic ad-insertion audio length differences when aligning timestamps.
- **Offline Share Extension Save**: User shares a URL while offline; Share Extension persists a pending import intent locally (including optional tags/notes) and submits it automatically with an idempotency key once connectivity returns.
- **Oversized, Malicious, or SSRF Payloads**: Ingestion enforces SSRF private-IP blocking, malicious URL filtering, response size limits, redirect hop limits, request deduplication, secret isolation, and strict HTML sanitization before storing or rendering.
- **HTTP 200 Incomplete Extraction**: A page returns HTTP 200 with a cookie wall, JS placeholder, or truncated teaser. System MUST detect incomplete body extraction rather than assuming HTTP 200 means success, and classify it as `partial_extraction` or `paywall_preview` with fallback to original web view.
- **PDF Support vs. Deferred P1 Formats**: Native DRM-free PDF import and reading (Reflowed reading mode + Original `PDFKit` layout with bounded on-device Vision OCR, implemented in `PDFOriginalDocumentView.swift` and `PDFDocumentImportModels.swift`) is supported in the iOS Library; password-encrypted, DRM-locked, or corrupted PDFs fail gracefully without attempting DRM removal. EPUB e-books, Newsletter email forwarding / Gmail OAuth sync, and desktop browser extensions remain deferred to `007-extended-sources-and-epub`; sharing an unsupported format (such as an EPUB file in P0) returns a clear unsupported-format notice with fallback to open the original URL.

## Clarifications

### Session 2026-12-06 (`/speckit-clarify` Walkthrough)

- **Q1: Where do manually saved URLs land vs. RSS subscription items?**
  - **Resolved**: Manually saved URLs (paste or Share Extension) land in `Queue`; newly fetched RSS/author subscription items land in `Inbox` for triage. *(User-facing Tab 2 subsequently renamed from `Inbox` to `Feeds` while keeping `Queue` unchanged and keeping backend/wire `inbox`/`queue`/`archive` states backward-compatible per Session 2026-12-17 Q6 below.)*
- **Q2: How are private/paywalled articles isolated from public discovery articles?**
  - **Resolved**: Strictly enforced via Constitution Three-Zone Separation: Zone A (public catalog metadata), Zone B (user private library state), Zone C (authorized full text/transcripts/derivatives scoped per user when private/paywalled, never exposed to Zone A).
- **Q3: What happens when a user unsubscribes from an RSS feed?**
  - **Resolved**: Unread `Inbox` items from that feed may be optionally cleared or left untouched per user choice, but items already moved to `Queue` or `Archive` (or having highlights/notes) MUST ALWAYS be preserved.
- **Q4: How does P0 handle paywalled articles and cross-app shares?**
  - **Resolved**: P0 never bypasses paywalls or assumes access to another native app's cookies/body; paywalled items show clear access-state badges (`paywall_preview` / `fallback_web`) with one-tap in-app browser fallback and lawful user-authorized save/retry. Full desktop browser-extension capture is scoped to `007-extended-sources-and-epub`.

### Session 2026-12-07 (Issue #1 Alignment)

- **Q5: Which non-article sources are required in P0 vs. deferred to P1 (`007`)?**
  - **Resolved**: Per Issue #1, X (Articles, Posts, Long Posts, Threads), WeChat Official Accounts, YouTube, Apple Podcasts, and Spotify Podcasts are in **P0** scope for `001`; PDF, Newsletter email forwarding / Gmail OAuth, desktop browser extensions, and EPUB remain in **P1** (`007`). *(PDF scope subsequently updated by Session 2026-12-17 Q7 below.)*

### Session 2026-12-17 (Constitution v1.2.0 — Personal Knowledge Library Positioning, `Feeds` Tab & PDF Scope Reconciliation)

- **Q6: How does the `Discover · Feeds · Queue · Search` user-facing navigation map onto backend/wire `LibraryItem.state` values?**
  - **Resolved**: Per Constitution v1.2.0, primary navigation uses strictly four user-facing entrypoints: **`Discover`**, **`Feeds`**, **`Queue`**, and **`Search`** — renaming **ONLY** Tab 2 from `Inbox` -> `Feeds` while keeping Tab 3 as **`Queue`** and preserving `Search`'s native standalone search role. **`Feeds`** is a clean vertical stream of subscribed RSS feeds, newsletters, and followed writers (with integrated subscription/source management) backed by backend/wire state `inbox`. **`Queue`** remains the clean vertical personal reading list (backed by wire state `queue`) for saved articles, PDFs, posts, videos, and podcasts, while `Notebook` (highlights & notes) and `Archive` (wire state `archive`) remain in secondary entrypoints (and iPad sidebar) — neither `Feeds` nor `Queue` may duplicate Discover's horizontal carousel architecture. **D6 Backward Compatibility**: Backend/wire API state enum values (`inbox`, `queue`, `archive`) and existing `/v1/*` JSON schemas remain 100% backward-compatible (`inbox` backs `Feeds`) and MUST NOT be renamed or broken without a separate versioned contract and ADR.
- **Q7: How is PDF import/reading scoped relative to `001` and `007-extended-sources-and-epub`?**
  - **Resolved**: Superseding Q5 for PDF only, native DRM-free PDF import and reading is now supported in the iOS Library (verified against `ios/Apps/ReaderPodApp/Features/Reader/PDFOriginalDocumentView.swift` and `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/PDFDocumentImportModels.swift`, supporting Reflowed mode, Original `PDFKit` layout, and bounded on-device Vision OCR). EPUB e-books, Newsletter email forwarding / Gmail OAuth sync, and desktop browser extensions remain scoped to `007-extended-sources-and-epub`.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (Unified Import Entrypoints)**: System MUST allow users on iOS and iPadOS to save URLs via in-app URL paste, native Share Extension (with optional tags/notes at save time), and lawful user-authorized in-app web capture, all routed through one unified Content Import Engine without blocking the share sheet.
- **FR-002 (Canonicalization & Idempotent Deduplication)**: System MUST canonicalize URLs (resolving redirects and stripping known tracking parameters), map cross-platform podcast episode identifiers where applicable, and enforce idempotent per-user deduplication on import without overwriting existing tags, notes, or progress.
- **FR-003 (Structured Article Extraction)**: System MUST separate fetching, parsing/normalization, and rendering, extracting title, author(s), source/publisher, canonical URL, publish timestamp, detected language, cover/inline media references, and ordered semantic content blocks (paragraphs, headings, lists, blockquotes, code blocks, tables, formulas, image captions, and links). Metadata-only extraction and full-content extraction MUST share the same canonical article identity, mature Defuddle/LinkeDOM parsing contract, SSRF/image URL validation, evidence/provenance fields, and explicit transient-vs-restricted failure states; the system MUST NOT fetch/store full article bodies merely to complete title/cover metadata or maintain independent regex metadata parsers.
- **FR-004 (Deterministic Content Locators)**: System MUST assign every extracted content block and transcript segment a deterministic, versioned `locator_id` (`blk_v1_<index>_<hash8>` for articles; deterministic timestamp/segment locator for transcripts) that remains stable across typography, layout, translation, annotation, and audio overlays.
- **FR-005 (P0 Multi-Source Coverage & iOS Library PDF Support)**: System MUST support P0 ingestion for standard web articles (including Medium, Substack, and major news sites), DRM-free PDFs (supported in the iOS Library with Reflowed and Original `PDFKit` modes + bounded on-device Vision OCR), X (Articles, Posts, Long Posts, Threads — offering user choice between saving the post or a linked external article), WeChat Official Accounts, YouTube videos, Apple Podcasts, and Spotify Podcasts. EPUB e-books, Newsletter email forwarding / Gmail OAuth sync, and desktop browser extensions remain scoped to `007-extended-sources-and-epub`.
- **FR-006 (Transcript-First, STT Fallback)**: For YouTube and Podcast sources, the system MUST resolve text in strict priority order: (1) authorized cache, (2) lawful existing subtitles, creator RSS transcripts, or authorized transcript providers, and (3) speech-to-text fallback ONLY on lawfully accessible audio when transcripts are missing or below quality bar. The system MUST record original audio language, transcript language, target language, track provenance (manual vs. auto), timestamps, and speaker labels when available; it MUST NOT mislabel translated captions as original-language transcripts or allow automated formatting to rewrite source meaning.
- **FR-007 (Explicit Access & Extraction States)**: System MUST classify every imported item into an explicit state (`public_full`, `authorized_full`, `paywall_preview`, `partial_extraction`, `fetch_failed`, or `unsupported_format`), display clear lock/status indicators, and provide one-tap fallback to view the original URL in an in-app browser or retry lawfully.
- **FR-008 (Ingestion Security & Privacy Isolation)**: System MUST enforce SSRF protection (blocking private/loopback/link-local ranges), malicious URL filtering, response size and redirect limits, HTML sanitization, request deduplication, secret isolation, and strict Three-Zone separation (Zone A public catalog metadata, Zone B private user library, Zone C private/authorized full text & transcripts) with zero cross-tenant leakage.
- **FR-009 (Unified Feeds, Queue & Archive IA with Backward-Compatible State Machine)**: System MUST preserve backward-compatible backend/wire library states (`inbox`, `queue`, `archive`) and existing `/v1/*` JSON schemas while presenting user-facing **`Feeds`** (clean vertical subscription stream backed by `inbox`, plus integrated subscription/source management) and **`Queue`** (clean vertical reading list backed by `queue`, alongside secondary `Archive` / `archive` and `Notebook` surfaces — never duplicating Discover's horizontal carousels). The library MUST support drag-to-reorder, pinning, filtering (format — Articles, PDFs, Audio/Transcripts — reading length, read/unread progress, source, tags), bulk actions (tag, archive, delete) with undo, compact and summary-preview list styles, swipe actions, favorites, reading progress (`locator_id` + scroll ratio), scroll position restoration, and native standalone full-text **`Search`** across Discover, Feeds, Queue, Archive, PDFs, and Notebook (highlights, notes, title, author, tags, and cached body text).
- **FR-010 (Offline Reading & Offline Save Queue)**: System MUST cache extracted article blocks, transcripts, and essential inline images locally so saved items remain fully readable offline, and MUST queue offline Share Extension saves and library edits locally for automatic idempotent sync upon reconnection.
- **FR-011 (RSS Subscriptions & Author Follows)**: System MUST support RSS/Atom feed subscriptions and author/publication following with incremental scheduled fetching, entry deduplication, feed error backoff with non-blocking health reporting, and clean unsubscription that delivers unseen items to `Feeds` (`inbox`) and preserves triaged `Queue`/`Archive` items and annotations.
- **FR-012 (Native iPhone & iPad Adaptation)**: System MUST deliver dedicated native iPhone (strict 4-entrypoint primary navigation `Discover · Feeds · Queue · Search`, Share Extension, system search) and native iPad (responsive multi-column layout, sidebar, Split View, keyboard shortcuts) experiences from a single shared domain and sync layer, supporting Dark/Light modes, Dynamic Type, VoiceOver, and Reduce Motion.
- **FR-013 (Parsing Quality Governance & Telemetry)**: System MUST monitor extraction success rate, failure classification, response latency, cache compliance, and per-item acquisition cost, and MUST gate parser or provider updates against fixed-version human-annotated regression fixtures (never equating HTTP 200 with complete extraction).

### Key Entities

- **CanonicalArticle**: Normalized content record (`id`, `source_type`: `web|x_post|x_article|wechat|youtube|podcast`, `canonical_url`, `source_domain`, `title`, `authors`, `published_at`, `detected_language`, `content_version`, `access_state`: `public_full|authorized_full|paywall_preview|partial_extraction|fetch_failed`, `visibility_zone`, `content_storage_ref`).
- **ContentBlock**: Ordered semantic unit within a `CanonicalArticle` (`locator_id`, `block_type`, `position`, `plain_text`, `rich_spans`, `media_ref`).
- **TranscriptDocument**: Structured transcript attached to a video/podcast `CanonicalArticle` (`id`, `article_id`, `audio_language`, `transcript_language`, `source_kind`: `manual_caption|auto_caption|rss_transcript|authorized_provider|stt`, `audio_version_hash`, `segments`: ordered `[locator_id, start_ms, end_ms, speaker, text]`).
- **LibraryItem**: Per-user library entry (`id`, `user_id`, `article_id`, `state`: `inbox|queue|archive` — canonical backward-compatible backend/wire enum values where `inbox` backs user-facing `Feeds`, `queue` backs `Queue`, and `archive` backs `Archive`, `queue_order`, `is_pinned`, `is_favorite`, `tags`, `note`, `progress_locator_id`, `progress_ratio`, `saved_via`: `manual|share_extension|authorized_web|rss`, `import_status`: `queued|processing|ready|fallback|failed`, `saved_at`, `archived_at`).
- **FeedSubscription**: Per-user subscription (`id`, `user_id`, `feed_id`, `status`: `active|paused|error`, `last_error_code`, `created_at`) linked to a shared `FeedSource` (`canonical_feed_url`, `etag`, `last_modified`, `next_poll_at`, `consecutive_failures`).
- **ImportJob**: Idempotent async ingestion record (`id`, `idempotency_key`, `user_id`, `submitted_url`, `source_type`, `status`, `retry_count`, `processing_started_at` short lease for safe queue redelivery/crash recovery, `error_category`, `cost_units`, `created_at`, `completed_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Multi-Source Extraction Quality)**: On a fixed-version human-annotated regression benchmark covering 20+ real publicly accessible English long-form articles (blogs, Substack, Medium, news), real WeChat Official Account articles, real X Articles/Threads, real YouTube lectures (including verified English subtitle baselines), and public Apple/Spotify Podcast episodes, at least 90% extract cleanly into structured `ContentBlock` or `TranscriptDocument` records with preserved headings, links, quotes, images, and timestamps, and 100% of failures or paywalls classify accurately and fall back cleanly without crashes or data loss.
- **SC-002 (Offline Reliability)**: 100% of successfully saved and extracted articles and transcripts remain openable, searchable locally, and readable on iPhone and iPad after enabling Airplane Mode, and 100% of offline Share Extension saves sync automatically upon reconnection without duplication.
- **SC-003 (Idempotency)**: Submitting the same canonical URL (with or without tracking query parameters) N times produces exactly 1 `LibraryItem` per user and preserves 100% of existing tags, notes, favorites, and reading progress.
- **SC-004 (Privacy & Paywall Isolation)**: Security and isolation tests confirm 0 cross-user reads of private library or authorized full-text records, 0 private/paywalled items leaking into public discovery queries, 0 paywall bypass attempts, and 100% rejection of private-network/SSRF target URLs.
- **SC-005 (Non-Blocking Share & Observable Baselines)**: Share Extension dismisses in under 1 second without waiting for remote parsing; baseline extraction p50/p95 latency, local cold-open time, per-item acquisition cost, and storage footprint are measured and recorded on real inputs before locking production SLAs.
- **SC-006 (Native iPhone & iPad Acceptance)**: Real iPhone and iPad simulator/device verification (with screenshots/recordings and failure-path evidence) confirms native iPhone 4-entrypoint primary navigation (`Discover`, `Feeds`, `Queue`, `Search`), Share Extension, `Queue` reorder/filter/bulk actions, and iPad multi-column split navigation + keyboard shortcuts.

## Assumptions

- Launch authentication mechanism (e.g., Sign in with Apple + Email OTP as designed in Figma) will be established in the foundational auth setup before Phase 2 user-scoped endpoints go live.
- Translation (`003`), TTS audio (`004`), and Folio (`005`) consume the `CanonicalArticle`, `ContentBlock.locator_id`, and `TranscriptDocument` contracts established here without altering core block identity semantics.
- Unverified technical candidates (local-only Realm Swift vs. SwiftData/SQLite, non-AWS managed PostgreSQL vendor, Firecrawl + Alexandria vs. Defuddle/Readability routing, and STT provider selection between Google Chirp 3 vs. Cloudflare Whisper Large V3 Turbo) remain open until resolved in Phase 0 spikes and ADRs inside `001`'s `/speckit-plan` phase.
- Native DRM-free PDF import/reading is supported in the iOS Library; Newsletter email forwarding, Gmail OAuth sync, desktop browser extensions, and EPUB reading remain explicitly deferred to `007-extended-sources-and-epub`.

## Joined reading lifecycle

The same URL is not permission to delete, merge, restore or overwrite another save. Removing from Queue archives it. Permanent deletion is separate. Explicit Mark Unread resets status and resume position, not a real visit. Preserve existing exact legacy completion without guessing at 95%.

Acceptance: a same-URL sibling and its annotations survive normal refresh, reconnect, concurrent save receipt, archive and local Undo. Preserve a changed or intentionally cleared note on conflict. A changed reading projection must agree across GET, list filters and the owner's sync stream. Never automatically submit private, user-authorized or unknown content for classification.

## Reuse of an existing readable save (#9)

An authenticated ordinary import must return the existing same-owner public save without contacting the origin when the request’s normalized URL is the exact stored canonical URL, current access checks permit reuse, and the stored body is readable. Pending, unavailable, private, other-owner and nonmatching URLs stay on the existing import path. Known resolver wrappers, including Apple News, still use normal URL resolution and final-publisher policy; this fast path does not infer new aliases or redirect destinations.

## Confirm a readable article save (#354)

A successful submission is not proof of a saved article. The existing import receipt may acknowledge work with a 201 and a queued, fallback, or failed item; only a ready item backed by a readable, authorized body is a completed article save. Metadata-only, unsupported, media-only web artifacts, inaccessible storage, and another owner's item do not satisfy this contract. Keep historical items, notes, and independent bookmarks unchanged; do not turn an unsuccessful article save into a new link-only save. For eligible bodies, opening without saving may populate the existing owner-scoped device cache, but must not create a Library item or imply a new entitlement.

### Library Search field (#624)

The approved iPhone Search directory ([#624](https://github.com/alexj11324/readerPod/issues/624), corrected in [#676](https://github.com/alexj11324/readerPod/issues/676)) is the library-sources prototype, not the earlier four-card frame. Use an always-visible native “Search your library” field below the navigation title; preserve the profile action and normal primary tabs. Show All Library, Favorites, Highlights and Archive as four full-width grouped rows, followed by Sources from saved items, Formats and Tags. No invented sources. Light and dark appearances share the same layout. Keep iPad split-view presentation and navigation, search results and playback unchanged.

### Loading-state parity (#664)

Initial content loads use inert placeholders in the same layout components as the ready state.
Keep back/navigation available. Do not display a raw import identifier, enable actions on
unloaded content, or replace cached content during a background refresh. Empty, offline,
and failed results must not be mistaken for an active load.


### Search source artwork (#678)

Keep the Sources rows and names unchanged. Show the verified publisher favicon: reuse bundled or previously cached artwork; on a cold miss, contact only the named public publisher's HTTPS origin for its favicon, then cache the real image. Do not send private library domains to a favicon aggregator or trigger cold brand enrichment; do not send article paths, cookies, credentials or referrers to the publisher. A true miss or failed safe fetch uses the globe. Never synthesize an icon.

### Incoming saves in Queue (#679)

A new reader can learn how to save a web article **into** Queue: start on the article in Safari, open its Share menu, and choose ReaderPod. Keep the Queue explanation informational. **See how** and the Queue menu's **How to save from Safari** open the same ReaderPod help page. The menu remains available after dismissing the tip. The page displays a clearly labeled, noninteractive screenshot of the real Safari share sheet, separate scalable instructions, and a note that app order can vary. It must not share a sample URL, present an outbound activity sheet, or turn the pictured controls into actions. Existing saved articles remain the primary content. An empty Queue explains its own state and offers a genuine URL import action. Its native form keeps a visible web-address label and a reachable Cancel action even with the keyboard open at the largest Dynamic Type size. Filtered, read, editing and loading states must not show first-save guidance. Dismissing the hint does not mark the share extension as set up.

The illustration is a crop of the real Safari share sheet on iOS 27.3, captured over the public-domain essay [Walking](https://www.gutenberg.org/files/1022/1022-h/1022-h.htm). It shows no personal suggestions or paired devices, and does not bundle assets exported from a design kit.
