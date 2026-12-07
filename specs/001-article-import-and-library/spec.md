# Feature Specification: Article Import & Unified Reading Library

**Feature Branch**: `001-article-import-and-library`

**Created**: 2026-12-06

**Status**: Reviewed (Walkthrough Ready — Pending ADR 0001 & Implementation)

**Input**: Issue #1 Section P0.2 ("内容导入、聚合与阅读库") — Save web articles via Share Extension or URL paste, extract structured readable content with fallback to source web page, organize into unified Inbox/Queue/Archive/Favorites/Tags with offline reading and full-text search, subscribe to RSS/authors, and enforce paywall/privacy isolation.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Save & Extract Web Articles with Fallback (Priority: P1)

As a reader on iPhone or iPad, I want to save a web article via the iOS/iPadOS Share Extension or by pasting a URL inside ReaderPod so that its title, author, source, publish date, clean body paragraphs, headings, quotes, links, and images are extracted into a readable, offline-capable article with deterministic paragraph locators — and if extraction fails, I can still open the original URL without losing the saved item.

**Why this priority**: Saving and cleanly parsing real web articles is the foundational entrypoint for all downstream reading, cross-language translation, TTS, and AI Co-Reader workflows.

**Independent Test**: Paste or share a real, publicly accessible English long-form article URL on iPhone and iPad; verify clean structured block extraction with stable `locator_id` values, offline readability after enabling Airplane Mode, idempotent duplicate URL handling, and graceful fallback to the original web page on an unparseable or paywalled URL.

**Acceptance Scenarios**:

1. **Given** an authenticated user on iPhone or iPad with network connectivity, **When** they paste or share a valid public English long-form article URL, **Then** ReaderPod creates a `Queue` library item, extracts canonical metadata and structured blocks (`locator_id`), caches the article locally for offline reading, and displays it cleanly in the reader.
2. **Given** the user saves the exact same canonical URL a second time, **When** the import completes, **Then** ReaderPod deduplicates the save idempotently, preserves existing highlights/notes/tags/reading progress, and informs the user the article is already in their library.
3. **Given** a URL whose page fails extraction (e.g., JS-only app shell, malformed HTML, or network timeout) or returns HTTP 401/403 paywall, **When** the user imports it, **Then** ReaderPod does NOT attempt paywall bypass, saves the bookmark metadata with an explicit `fallback_web` status, and offers a one-tap option to open the original website in an in-app Safari view (`SFSafariViewController`).
4. **Given** a previously saved and extracted article, **When** the device goes completely offline (Airplane Mode), **Then** the user can still open, scroll, and read the full cached article and images without error.

---

### User Story 2 - Unified Inbox, Queue, Archive, Organization & Search (Priority: P2)

As a reader managing dozens of saved articles and subscriptions, I want a unified library with clear `Inbox` (new subscription items), `Queue` (saved for later reading), and `Archive` (finished/dismissed) states, plus Favorites, Tags, reading progress, and local/server full-text search, tailored natively for both iPhone and iPad.

**Why this priority**: Matter-style triage (`Inbox` -> `Queue` -> `Archive`) keeps reading lists calm and actionable and establishes the canonical library state machine required by sync and discovery.

**Independent Test**: Move items across `Inbox`, `Queue`, and `Archive`, apply favorites and tags, update reading progress, and run full-text searches offline and online on both iPhone (tab layout) and iPad (multi-column split view with keyboard shortcuts).

**Acceptance Scenarios**:

1. **Given** a new article arriving from a subscribed RSS feed, **When** ingestion completes, **Then** it appears in `Inbox` (not `Queue`), allowing the user to triage it to `Queue`, `Archive`, or dismiss it.
2. **Given** an article saved manually via URL paste or Share Extension, **When** import succeeds, **Then** it lands directly in `Queue`.
3. **Given** items across `Inbox`, `Queue`, and `Archive` with tags and favorites, **When** the user searches by title, author, tag, or body keyword (online or offline for locally cached items), **Then** matching items appear with clear state badges and resume at their saved `locator_id` progress.

---

### User Story 3 - Compliant RSS Subscriptions & Author Follows (Priority: P3)

As a reader following independent writers and publications, I want to subscribe to RSS/Atom feeds and follow authors inside ReaderPod so that new articles are incrementally fetched, deduplicated, and delivered to my `Inbox`, while allowing me to unsubscribe cleanly and see clear status when a feed fails.

**Why this priority**: RSS/Atom ingestion powers both user-curated reading and the zero-user cold-start pipeline for Discover (`002-discover-and-cold-start`).

**Independent Test**: Subscribe to a valid public RSS/Atom feed, trigger scheduled/manual refresh, verify new entries land deduplicated in `Inbox`, simulate a 404/timeout feed error and confirm non-blocking health reporting, then unsubscribe and verify no future items arrive while previously saved `Queue`/`Archive` items remain intact.

**Acceptance Scenarios**:

1. **Given** a valid RSS or Atom feed URL, **When** the user subscribes, **Then** ReaderPod validates the feed, fetches recent entries incrementally, deduplicates by canonical URL/GUID, and delivers unseen items to `Inbox`.
2. **Given** a subscribed feed returns repeated HTTP 404/5xx errors or invalid XML, **When** background polling runs, **Then** ReaderPod applies exponential backoff, surfaces a non-intrusive feed health warning in subscription management, and does not affect other feeds or local reading.
3. **Given** a user unsubscribes from a feed, **When** unsubscription completes, **Then** polling stops for that user while articles already triaged to `Queue` or `Archive` are preserved.

---

### Edge Cases

- **Paywalled / Private URLs**: User shares a URL behind a login/paywall. System MUST NOT attempt credential sharing, paywall scraping, or exposing any user-authorized full text into Zone A (public catalog).
- **URL Redirects & Tracking Parameters**: `utm_*`, `ref`, `fbclid`, and HTTP 301/302 redirects resolve to a single canonical URL before deduplication.
- **Offline Share Extension Save**: User shares a URL while offline; Share Extension persists a pending import intent locally and automatically submits it with an idempotency key once connectivity returns.
- **Oversized or Malicious Payloads**: Extraction enforces response size limits, redirect hop limits, SSRF private-IP blocking, and HTML sanitization before storing or rendering.
- **Non-Article URLs (PDF / Video / Binary)**: Non-HTML MIME types return a clear unsupported-in-P0 message with fallback to open the original URL (PDF/YouTube/EPUB handled in `007`).

## Clarifications

### Session 2026-12-06 (`/speckit-clarify` Walkthrough)

- **Q1: Where do manually saved URLs land vs. RSS subscription items?**
  - **Resolved**: Manually saved URLs (paste or Share Extension) land in `Queue`; newly fetched RSS/author subscription items land in `Inbox` for triage (matching Matter's mental model).
- **Q2: How are private/paywalled articles isolated from public discovery articles?**
  - **Resolved**: Strictly enforced via Constitution Three-Zone Separation: Zone A (public catalog metadata), Zone B (user private library state), Zone C (authorized full text/derivatives stored under user-scoped R2 prefixes and cache keys when private/paywalled, never exposed to Zone A).
- **Q3: What happens when a user unsubscribes from an RSS feed?**
  - **Resolved**: Unread `Inbox` items from that feed may be optionally cleared or left untouched per user choice, but items already moved to `Queue` or `Archive` (or having highlights/notes) MUST ALWAYS be preserved.
- **Q4: Should P0 URL import support arbitrary paywall cookies from the user's browser?**
  - **Resolved**: Out of scope for P0 URL import; P0 handles publicly accessible URLs cleanly and falls back to `SFSafariViewController` for paywalled pages. Authorized browser-extension capture is scoped to `007-extended-sources-and-epub`.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: System MUST allow users on iOS and iPadOS to save web article URLs via both in-app URL paste and the native iOS/iPadOS Share Extension.
- **FR-002**: System MUST canonicalize URLs (resolving redirects and stripping known tracking parameters) and enforce idempotent per-user deduplication on import.
- **FR-003**: System MUST extract title, author(s), source/publisher, canonical URL, publish timestamp, detected language, cover/inline image references, and ordered semantic content blocks (paragraphs, headings, lists, blockquotes, code blocks, links).
- **FR-004**: System MUST assign every extracted content block a deterministic, versioned `locator_id` (`blk_v1_<index>_<hash8>`) that remains stable across client layout, typography, and downstream translation/audio overlays.
- **FR-005**: System MUST provide a graceful `fallback_web` state opening the original URL in `SFSafariViewController` whenever extraction fails, times out, or encounters a paywall/unsupported MIME type.
- **FR-006**: System MUST enforce SSRF protection (blocking loopback/private/link-local IP ranges), response size limits, redirect limits, and strict HTML sanitization during extraction.
- **FR-007**: System MUST implement unified library lifecycle states (`inbox`, `queue`, `archive`) with deterministic transitions, favorites, user-defined tags, reading progress (`locator_id` + scroll ratio), and full-text search across title, author, tags, and cached body text.
- **FR-008**: System MUST cache extracted article blocks and essential inline images locally on iOS/iPadOS so saved articles remain fully readable offline without network connectivity.
- **FR-009**: System MUST support RSS/Atom feed subscription, author following, incremental scheduled fetching via Cloudflare Cron/Queues/Workflows (no always-on polling daemon), entry deduplication, feed error backoff/reporting, and clean unsubscription.
- **FR-010**: System MUST strictly isolate Zone A (public metadata), Zone B (user library state), and Zone C (private/authorized full text & assets); private/paywalled content MUST NEVER leak into public discovery or another user's cache.
- **FR-011**: System MUST support native iPhone navigation (tab bar, Share Extension, Spotlight/system search) and native iPad responsive layout (multi-column `NavigationSplitView`, sidebar, Split View, keyboard shortcuts) from a single shared Swift project.
- **FR-012**: System MUST queue Share Extension saves locally when offline and synchronize them automatically with idempotency keys when connectivity resumes.

### Key Entities

- **CanonicalArticle**: Normalized article record (`id`, `canonical_url`, `source_domain`, `title`, `authors`, `published_at`, `detected_language`, `content_version`, `extraction_status`, `visibility_zone`, `r2_content_key`).
- **ContentBlock**: Ordered semantic unit within a `CanonicalArticle` (`locator_id`, `block_type`, `position`, `plain_text`, `rich_spans`, `media_ref`).
- **LibraryItem**: Per-user library entry (`id`, `user_id`, `article_id`, `state`: `inbox|queue|archive`, `is_favorite`, `tags`, `progress_locator_id`, `progress_ratio`, `saved_via`: `manual|share_extension|rss`, `saved_at`, `archived_at`).
- **FeedSubscription**: Per-user subscription (`id`, `user_id`, `feed_id`, `status`: `active|paused|error`, `last_error_code`, `created_at`) linked to a shared `FeedSource` (`canonical_feed_url`, `etag`, `last_modified`, `next_poll_at`, `consecutive_failures`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: On a benchmark suite of 20 real, publicly accessible English long-form articles (blogs, Substack, technical essays, news), >= 90% extract cleanly into structured `ContentBlock` arrays preserving headings, links, quotes, and images, and 100% of failures gracefully fall back to the original URL without app crashes or data loss.
- **SC-002**: 100% of successfully saved and extracted articles remain openable and fully readable on iPhone and iPad after enabling Airplane Mode.
- **SC-003**: Submitting the same URL (with or without `utm_*` tracking parameters) N times produces exactly 1 `LibraryItem` per user and preserves existing tags, favorites, and reading progress.
- **SC-004**: Security/isolation verification confirms 0 cross-user reads of Zone B/C records and 0 private/paywalled articles appearing in Zone A queries.
- **SC-005**: Baseline extraction p50/p95 latency, local cold-open time, and per-article R2 storage footprint are measured and recorded in `verification-plan.md` before setting hard production SLAs.
- **SC-006**: Both iPhone and iPad simulators/devices pass real UI verification (screenshots/recordings) demonstrating native iPhone tabs + Share Extension and iPad multi-column sidebar + keyboard shortcuts.

## Assumptions

- Launch authentication mechanism (e.g., Sign in with Apple + JWT/session tokens) will be finalized in the foundational auth setup before Phase 2 backend endpoints go live.
- Translation (`003`), TTS audio (`004`), and AI Co-Reader (`005`) consume the `CanonicalArticle` + `ContentBlock.locator_id` contract established here without altering its core block identity semantics.
- Unverified technical candidates (Readability vs. Defuddle, local-only Realm Swift vs. SwiftData/SQLite, managed non-AWS PostgreSQL vendor) remain open until resolved in Phase 0 spikes and ADRs.
