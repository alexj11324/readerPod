# Feature Specification: Extended Ingestion Sources, Podcasts, Knowledge Exports & EPUB (P1 Post-MVP)

**Feature Branch**: `007-extended-sources-and-epub`

**Created**: 2026-12-07

**Last Updated**: 2026-12-07

**Status**: Draft — P1 Post-MVP (Depends on P0 specs `001`–`006`; aligned with Constitution v1.1.0 & Accepted ADRs `0001`–`0005`)

**Input**: Roadmap `007-extended-sources-and-epub` (P1 Post-MVP) — Newsletter forwarding (Cloudflare Email Routing/Sending) + optional Gmail OAuth sync; desktop browser import extensions (Safari/Chrome/Firefox); PDF import; Notion/Obsidian/Readwise/Quote/Send-to-Kindle exports; native podcast transcript sync + optional AI dual-host podcast (explicitly distinct from faithful TTS); and EPUB reading (TOC, dynamic pagination, CFI/locator bridge, strict license-compliant references, no macOS page-curl).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Newsletter Forwarding (Cloudflare Email Routing) & Optional Gmail OAuth Sync (Priority: P1)

As a reader subscribed to independent email newsletters (Substack, Beehiiv, Stratechery, Ghost, etc.), I want a dedicated ReaderPod forwarding email address — and an optional Gmail OAuth newsletter sync — so that my newsletters arrive cleanly in my `Inbox` alongside RSS feeds, stripped of tracking pixels and email clutter, without exposing my private subscriptions to other users.

**Why this priority**: Email newsletters are one of the highest-volume long-form reading sources for Matter-style readers, and Cloudflare Email Routing + Sending (ADR 0004) enables a zero-AWS, low-cost inbound pipeline.

**Independent Test**: Provision a per-user forwarding address (`<alias>@mail.readerpod.example`), send a real HTML newsletter (and a newsletter confirmation email), verify SPF/DKIM checks, tracking-pixel stripping, canonical `ContentBlock` extraction, and delivery to `Inbox` in Zone C; test sender blocking and address rotation; separately connect a test Gmail account with minimal `gmail.readonly` scope for selected senders, verify incremental sync, then revoke Gmail OAuth and confirm graceful non-destructive disconnection and token purge.

**Acceptance Scenarios**:

1. **Given** an authenticated user enables Newsletter Forwarding in Settings, **When** they subscribe to a newsletter using their dedicated `<alias>@mail.readerpod.example` address, **Then** Cloudflare Email Routing delivers the inbound message to the Email Worker, which validates SPF/DKIM, strips tracking pixels and malicious scripts, extracts structured `ContentBlock`s (`blk_v1_*`), stores the content privately in Zone C, and delivers the issue to the user's `Inbox`.
2. **Given** a newsletter provider sends a double-opt-in confirmation email to the user's ReaderPod alias, **When** inbound routing receives it, **Then** ReaderPod surfaces the confirmation email safely in `Inbox` (or forwards confirmation details via Cloudflare Email Sending) so the user can confirm their subscription without losing the link.
3. **Given** a user opts into Gmail OAuth sync (after Google API verification/compliance sign-off) and selects specific newsletter senders or labels, **When** scheduled sync runs, **Then** only matching messages are ingested incrementally into Zone C `Inbox` with deduplication by RFC 5322 `Message-ID`; if the user revokes OAuth or Google invalidates the refresh token, ReaderPod pauses Gmail sync gracefully, surfaces a reconnect prompt, purges revoked tokens, and preserves 100% of already-imported issues and annotations.
4. **Given** a user receives spam or unwanted emails on their forwarding address, **When** they block a sender or rotate their forwarding alias, **Then** blocked senders are rejected at the Cloudflare Email Worker edge and old rotated aliases stop accepting mail immediately.

---

### User Story 2 - Desktop Browser Import Extensions (Safari, Chrome & Firefox) (Priority: P1)

As a reader discovering long-form essays and lawfully subscribed articles on a desktop browser (Safari, Chrome, or Firefox), I want a lightweight one-click browser extension strictly for saving pages (with optional tags/note and user-authorized DOM capture for pages I am already signed into) directly into my ReaderPod `Queue` so I can read and listen on iPhone and iPad later.

**Why this priority**: Many knowledge workers discover articles on desktop while preferring to read on iPhone/iPad; Constitution Principle II explicitly scopes browser extensions strictly as import entrypoints (never a standalone web reader).

**Independent Test**: Install the Safari Web Extension and Chrome/Firefox Manifest V3 extension; authenticate with an import-scoped token; save (a) a public blog URL, (b) a lawfully logged-in paywalled article via explicit user-triggered authorized DOM capture, and (c) a duplicate URL with tags/note; verify all items appear in iPhone/iPad `Queue` via `006` delta sync and that user-captured DOM content is stored strictly in Zone C (`owner_user_id = user_id`) with zero leakage to Zone A.

**Acceptance Scenarios**:

1. **Given** a user clicks the ReaderPod toolbar icon in Safari, Chrome, or Firefox on a public article page, **When** they optionally add tags or a note and click Save, **Then** the extension submits the URL to the unified import API with an `Idempotency-Key` and confirms save status without navigating away or rendering a web reader UI.
2. **Given** a user is lawfully signed into a publisher website in their own desktop browser, **When** they explicitly choose "Save with current page content", **Then** the extension extracts the sanitized rendered DOM from the active tab only, uploads it to the user's private Zone C storage (`access_state: authorized_full`), and NEVER shares that full text with Zone A or any other user.
3. **Given** the user's browser extension token is revoked from iOS/iPadOS Settings, **When** the extension attempts another save, **Then** the API rejects it (`401`) and prompts re-authentication without affecting other active devices.

---

### User Story 3 - PDF Document Import & Reflowable / Original Reading (Priority: P2)

As a reader reviewing research papers, whitepapers, and reports in PDF format, I want to import DRM-free PDFs from iOS/iPadOS Files, Share Sheet, or browser extensions into my ReaderPod library so I can read them in either native original layout (`PDFKit`) or structured reflowed text (enabling cross-language translation, TTS, highlights, and notes with deterministic page/block locators).

**Why this priority**: PDFs are a high-demand P1 reading format for academic and technical readers, but must remain decoupled from P0 article launch.

**Independent Test**: Import (a) a clean text-based multi-page English research PDF, (b) a scanned image-only PDF, (c) a password-protected/DRM PDF, and (d) an oversized/corrupted file; verify text-based PDFs extract TOC/blocks with `pdf_v1_p<page>_*` locators and support both `PDFKit` and reflowed reading/highlights; verify scanned PDFs fall back cleanly to native `PDFKit` with a clear notice; verify encrypted/corrupted PDFs fail gracefully without crashing.

**Acceptance Scenarios**:

1. **Given** a user shares or uploads a valid, DRM-free text-based PDF within size/page limits (e.g., <= 50 MB / 500 pages), **When** ingestion completes via Cloudflare Workflows, **Then** the raw PDF is stored privately in Zone C R2 (`private/<user_id>/pdfs/<id>.pdf`), structured text blocks and outline/TOC are extracted with deterministic `pdf_v1_p<page>_<pos>_<hash8>` locators, and the user can toggle between native `PDFKit` layout and reflowed text mode.
2. **Given** a user imports a scanned image-only PDF with little or no embedded text layer, **When** extraction detects low text density, **Then** ReaderPod classifies it as `partial_extraction` (original layout only), opens it cleanly in native `PDFKit` without garbled text, and informs the user that reflow/translation is unavailable for un-OCR'd scans.
3. **Given** a user attempts to import a password-encrypted, DRM-locked, or malformed PDF, **When** validation runs, **Then** ReaderPod rejects it safely with `unsupported_drm_pdf` or `malformed_document` and never attempts DRM removal.

---

### User Story 4 - Knowledge Exports: Notion, Obsidian, Readwise, Quote Sharing & Send-to-Kindle (Priority: P2)

As a reader building a personal knowledge base, I want to export my highlights, notes, and articles to Obsidian, Notion, Readwise, shareable quote cards, and Send-to-Kindle — prioritized by user demand — with idempotent incremental syncing and clean credential revocation.

**Why this priority**: Matter's strongest retention loop for power readers is seamless export of highlights and notes into their PKM tools (Obsidian, Notion, Readwise) alongside social quote sharing.

**Independent Test**: Configure and test each export connector individually: (a) generate Obsidian Markdown files with YAML frontmatter and `locator_id` deep links, (b) sync highlights/notes to a Notion database via OAuth and re-run to verify zero duplicates, (c) push highlights to Readwise API and verify idempotency, (d) render and share a native SwiftUI quote card image in Dark & Light modes, and (e) send a public/user-owned article to a configured Kindle email via Cloudflare Email Sending.

**Acceptance Scenarios**:

1. **Given** a user connects Notion (OAuth) or Readwise (API token) and triggers sync (manual or automatic on new highlight), **When** export executes via Cloudflare Queues, **Then** highlights and notes are exported idempotently (deduplicated by `highlight_id` / `note_id`) with rate-limit backoff; revoking the connector immediately deletes stored encrypted tokens without affecting ReaderPod data.
2. **Given** a user configures Obsidian export on iPhone or iPad, **When** they export an article or their Notebook, **Then** ReaderPod writes clean, template-customizable Markdown files (YAML frontmatter, source URL, `readerpod://` `locator_id` deep links, highlights, and notes) to their chosen Files / iCloud Drive / Obsidian vault folder.
3. **Given** a user selects a highlight and taps "Share Quote", **When** the native SwiftUI quote card sheet opens, **Then** they can customize theme/attribution and export a crisp, high-craft image via the native iOS/iPadOS share sheet.
4. **Given** a user configures their personal Kindle email address and taps "Send to Kindle" on an eligible public or user-owned article, **When** delivery runs via Cloudflare Email Sending, **Then** ReaderPod packages a clean EPUB/HTML attachment within Kindle size limits and emails it to the user's verified Kindle address, refusing to redistribute unauthorized third-party paywalled full text.

---

### User Story 5 - Native Podcast Transcript Sync & Optional AI Dual-Host Podcast (Priority: P2)

As a podcast listener and long-form reader, I want native podcast playback tightly synchronized with verified transcripts (`TranscriptDocument`) — and an optional, clearly labeled **AI Dual-Host Podcast** generator for long articles that is strictly distinct from faithful full-text TTS (`004`).

**Why this priority**: Synchronized native podcast playback completes the audio-reading loop from `001`/`004`, while AI dual-host conversational summaries are an optional P1 Pro delight feature that must never be confused with faithful full-text audio reading.

**Independent Test**: Play a real public podcast episode with a `TranscriptDocument` (`trn_v1_*`) on iPhone and iPad, verify segment-level synchronized highlighting, tap-to-seek on transcript lines, dynamic ad-offset nudge adjustment, background playback (`MPNowPlayingInfoCenter`), and `006` listening progress sync; separately trigger an optional AI Dual-Host Podcast on a long English article, verify clear "AI-Generated Discussion — Not a Faithful Reading" disclosure, Pro/quota enforcement, Zone C R2 caching, and zero interference with faithful TTS (`004`).

**Acceptance Scenarios**:

1. **Given** a podcast episode with a resolved `TranscriptDocument` (`trn_v1_*`), **When** the user plays the native podcast audio via `AVPlayer`, **Then** the reader highlights the active transcript segment in real time, allows tapping any segment to seek audio, supports background playback and Lock Screen controls, and provides a manual timestamp offset control (`±` seconds) to compensate for dynamic ad insertion.
2. **Given** a Pro user explicitly opts to generate an **AI Dual-Host Podcast** for a saved article, **When** the Cloudflare Workflow generates the script (via Cloudflare AI Gateway `/compat`) and synthesizes two distinct voices, **Then** the resulting audio is stored privately in Zone C R2 (`private/<user_id>/ai-podcasts/<id>.m4a`), displays a persistent **"AI-Generated Discussion (Summary — Not Faithful Full-Text Reading)"** badge, and stays completely separate from faithful Original/Translated TTS (`004`).
3. **Given** a user exceeds their AI Dual-Host Podcast monthly quota or cancels Pro, **When** they attempt a new generation, **Then** the backend returns `403` / `429` with clear messaging while previously generated cached episodes and faithful reading remain unaffected.

---

### User Story 6 - DRM-Free EPUB Reading with TOC, Dynamic Pagination & CFI/Locator Bridge (Priority: P3)

As a reader who occasionally imports DRM-free EPUB e-books alongside articles, I want a clean, native EPUB reader on iPhone and iPad with Table of Contents navigation, dynamic pagination, customizable typography/themes, and a bidirectional **EPUB CFI <-> canonical `locator_id`** bridge so my highlights, notes, cross-language translation, TTS, and sync work seamlessly — built strictly with license-compatible libraries and zero skeuomorphic macOS page-curl.

**Why this priority**: Constitution Principle I classifies EPUB as a P1 supplementary capability that must never block or distort the article-first P0 MVP.

**Independent Test**: Import (a) a valid DRM-free EPUB 3 book with multi-level TOC, footnotes, and images, (b) a valid EPUB 2 book, and (c) a DRM-encrypted EPUB; verify TOC navigation, dynamic pagination across font-size and orientation changes on iPhone and iPad, round-trip highlight/progress restoration via CFI <-> `epub_v1_*` locator across devices (`006`), license audit compliance, and clean rejection of DRM EPUBs.

**Acceptance Scenarios**:

1. **Given** a user imports a DRM-free EPUB 2 or EPUB 3 file from Files or Share Sheet, **When** ingestion completes, **Then** the file is stored privately in Zone C R2 (`private/<user_id>/epubs/<id>.epub`) and cached locally, spine items and TOC (Nav/NCX) are parsed, and every readable block maps bidirectionally between a standard **EPUB CFI** and a deterministic `epub_v1_<spine_idx>_<pos>_<hash8>` `locator_id`.
2. **Given** the user reads an EPUB on iPhone or iPad and changes font size, line height, margins, theme (Light/Dark/Sepia/Pure-Black), or rotates the device, **When** dynamic pagination recalculates, **Then** the reader preserves the exact current `locator_id` / CFI position without jumping chapters, and highlights/notes/reading progress sync cleanly to the other device (`006`).
3. **Given** the user attempts to import an Adobe ADEPT / FairPlay / LCP DRM-encrypted EPUB, **When** validation inspects `META-INF/encryption.xml`, **Then** ReaderPod rejects it cleanly with `unsupported_drm_epub` and never attempts DRM stripping.
4. **Given** EPUB reading is later brought to macOS in a post-MVP spec, **When** page transitions are implemented, **Then** skeuomorphic page-curl animations are explicitly prohibited (Constitution Principle I); iOS/iPadOS defaults to clean horizontal slide or continuous scroll with Reduce Motion support.

---

### Native Files original custody (#337)

A successful verified-owner Files import retains the already-validated PDF or DRM-free EPUB original in that owner's existing local archive, alongside its typed private Library entry. The file is staged until that owner's Library write commits and shares the existing owner-only erasure path. A migrated store without its active signed recipient never opens or enumerates any signed owner's files, and a single-record lookup is scoped in the same way as the Library list. A preview, rejection, or abandoned selection must not create an archived original. A local Files import does not grant or trigger cloud transmission, and the PDFKit byte-reopen test does not substitute for an actual Original Layout interaction on the signed candidate.

### Edge Cases

- **Gmail OAuth Scope / Verification Delay or Revocation**: Google restricted-scope (`gmail.readonly`) verification/CASA audit may take weeks. Newsletter Forwarding (Cloudflare Email Routing) ships independently and does NOT block on Gmail OAuth approval. If Gmail OAuth is revoked, all previously imported newsletters remain intact in Zone B/C.
- **Third-Party Connector Rate Limits & API Changes (Notion / Readwise)**: External API 429/5xx errors trigger exponential backoff in Cloudflare Queues with dead-letter visibility and per-connector health status in Settings; failures never block local highlighting or reading.
- **License-Incompatible Reference Code (EPUB & Translation Tools)**: Referencing Readium Swift Toolkit (BSD-3-Clause) or Foliate.js (MIT) is permitted after documented license review; copying or adapting AGPL/GPL code (e.g., Anx Reader, Readest) is strictly prohibited and enforced in PR license checks.
- **Encrypted / Oversized / Malicious Uploads (PDF & EPUB)**: All file uploads enforce magic-byte verification, zip-bomb / decompression ratio guards (for EPUB ZIP containers), max file size limits (50 MB PDF / 100 MB EPUB), HTML/SVG sanitization, and Zone C per-user prefix isolation.
- **Dynamic Ad Insertion in Podcasts**: Podcast audio files may change length over time due to dynamically inserted ads, shifting timestamps relative to a cached `TranscriptDocument`. Client provides a per-episode millisecond offset nudge and tracks `audio_version_hash` to avoid silent drift.
- **AI Dual-Host Podcast Hallucination / Attribution**: Generated dual-host scripts MUST be grounded solely in the source article's `ContentBlock`s, clearly labeled as an AI summary/discussion, and strictly separated from faithful full-text TTS (`004`).

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (Cloudflare Email Routing Newsletter Forwarding)**: System MUST provision revocable, rotatable per-user inbound forwarding addresses (`<alias>@mail.readerpod.example`) via Cloudflare Email Routing -> Email Worker -> Cloudflare Queue, enforcing SPF/DKIM verification, sender blocklists, tracking-pixel removal, HTML sanitization, canonical `blk_v1_*` extraction, and Zone C private storage delivered to `Inbox`.
- **FR-002 (Optional Gmail OAuth Newsletter Sync)**: System MUST support optional user-consented Gmail OAuth (`gmail.readonly` minimal scope, gated behind Google API compliance review) synced strictly for user-selected senders/labels, deduplicated by `Message-ID`, with encrypted token storage and non-destructive revocation/disconnect.
- **FR-003 (Import-Only Desktop Browser Extensions)**: System MUST provide Safari Web Extension and Chrome/Firefox Manifest V3 extensions scoped strictly to content import (URL save, tags/note, and explicit user-triggered authorized DOM capture stored privately in Zone C), authenticated via revocable import-scoped tokens, with zero standalone web reader UI and zero paywall bypassing.
- **FR-004 (DRM-Free PDF Import & Dual Reading Modes)**: System MUST support uploading/sharing DRM-free PDFs (enforcing size, page, and magic-byte limits), storing binaries privately in Zone C R2, extracting TOC/text blocks with deterministic `pdf_v1_p<page>_<pos>_<hash8>` locators, supporting native `PDFKit` + reflowed text views, and falling back cleanly to `PDFKit` for scanned/image-only PDFs while rejecting DRM/encrypted PDFs (`unsupported_drm_pdf`).
- **FR-005 (Demand-Prioritized Knowledge Exports)**: System MUST provide modular, idempotent export connectors for Obsidian (local/iCloud Drive Markdown + YAML frontmatter + `locator_id` deep links), Notion (OAuth database sync), Readwise (API token highlight sync), native SwiftUI Quote Cards, and Send-to-Kindle (Cloudflare Email Sending for eligible public/user-owned items), each with isolated failure handling and token revocation.
- **FR-006 (Native Podcast Transcript Sync)**: System MUST synchronize native `AVPlayer` podcast playback (including background audio and `MPNowPlayingInfoCenter`) with `TranscriptDocument` (`trn_v1_*`) segments, supporting tap-to-seek, dynamic ad-insertion timestamp offset calibration, and `006` cross-device listening progress sync.
- **FR-007 (Optional AI Dual-Host Podcast — Distinct from Faithful TTS)**: System MAY offer an opt-in, Pro-gated **AI Dual-Host Podcast** generator orchestrated via Cloudflare Workflows + Cloudflare AI Gateway (`/compat`) + TTS provider abstraction, stored privately in Zone C R2, enforcing per-user quotas/cost caps, and displaying an explicit permanent disclosure distinguishing it from faithful full-text TTS (`004`).
- **FR-008 (DRM-Free EPUB Reader & CFI/Locator Bridge)**: System MUST support importing DRM-free EPUB 2/3 files (rejecting DRM via `META-INF/encryption.xml` and guarding against zip-bombs), rendering TOC and dynamic pagination on iPhone and iPad with Accessibility (Dynamic Type, VoiceOver, themes, Reduce Motion), bridging EPUB CFI <-> `epub_v1_<spine_idx>_<pos>_<hash8>` locators for unified highlights/notes/translation/TTS/sync, and prohibiting skeuomorphic page-curl on future macOS.
- **FR-009 (Per-Source License, ToS & Security Verification Gate)**: Every extended source, connector, and EPUB library MUST pass a documented License / API Terms-of-Service / Security review record (`docs/adr/` or feature compliance checklist) before enablement; zero license-incompatible copyleft copying is permitted.
- **FR-010 (Zero Regression to P0 Article-First Experience)**: None of the P1 extended sources or EPUB capabilities may add primary tabs beyond the strict 4-entrypoint navigation (`Discover`, `Inbox`, `Queue`, `Search`) or degrade P0 article load/scroll/sync performance.

### Key Entities

- **NewsletterAlias**: Per-user Cloudflare Email Routing address (`id`, `user_id`, `local_part` UNIQUE, `status`: `active|rotated|disabled`, `blocked_senders_json`, `created_at`, `rotated_at`).
- **GmailConnection**: Optional encrypted OAuth connection (`id`, `user_id` UNIQUE, `encrypted_refresh_token`, `selected_senders_json`, `selected_labels_json`, `last_history_id`, `status`: `active|revoked|error`, `last_synced_at`).
- **BrowserExtensionToken**: Revocable import-only credential (`id`, `user_id`, `browser`: `safari|chrome|firefox`, `token_hash`, `label`, `last_used_at`, `revoked_at`).
- **DocumentAsset**: Zone C binary record for imported PDF or EPUB (`id`, `user_id`, `article_id` FK -> `CanonicalArticle`, `asset_kind`: `pdf|epub`, `r2_binary_key`, `file_size_bytes`, `sha256`, `page_count_or_spine_count`, `has_text_layer`, `drm_status`: `drm_free|drm_rejected`, `toc_json`, `created_at`).
- **ExportIntegration**: Per-user external PKM/export connector (`id`, `user_id`, `provider`: `notion|readwise|obsidian|kindle`, `encrypted_credentials`, `config_json`, `status`: `active|paused|revoked|error`, `last_synced_at`, `last_error_code`).
- **ExportDeliveryLog**: Idempotent export tracking (`id`, `integration_id`, `entity_type`: `highlight|note|library_item`, `entity_id`, `external_id`, `status`: `synced|failed`, `synced_at`).
- **AiPodcastEpisode**: Optional AI dual-host discussion record (`id`, `user_id`, `article_id`, `target_language`, `status`: `queued|scripting|synthesizing|ready|failed`, `r2_audio_key`, `r2_script_key`, `duration_seconds`, `cost_units`, `disclosure_label`, `created_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Per-Source Compliance Gate)**: 100% of enabled P1 sources, connectors, and EPUB dependencies have a signed-off License / ToS / Security verification record (zero copyleft/AGPL violations, zero paywall bypasses, zero AWS services).
- **SC-002 (Newsletter & Extension Delivery Reliability)**: Inbound Cloudflare Email Routing newsletters extract cleanly into `Inbox` with 100% tracking-pixel stripping and 0 cross-tenant leaks; Safari/Chrome/Firefox extensions save URLs and authorized Zone C DOM captures idempotently into `Queue` across iPhone/iPad sync.
- **SC-003 (PDF & EPUB Robustness)**: 100% of DRM-encrypted or malformed PDF/EPUB test fixtures fail safely without crashes or DRM bypass; 100% of valid DRM-free EPUB highlights/progress round-trip accurately via EPUB CFI <-> `epub_v1_*` locator across font-size changes and iPhone/iPad sync.
- **SC-004 (Idempotent PKM Exports)**: Re-running Notion, Readwise, and Obsidian exports N times produces 0 duplicate highlights or notes; revoking any OAuth/API connector immediately purges stored credentials while preserving 100% of ReaderPod user data.
- **SC-005 (Podcast Sync & AI Dual-Host Distinction)**: Native podcast playback maintains synchronized `trn_v1_*` highlighting with working offset calibration; 100% of AI Dual-Host Podcast surfaces display explicit non-faithful-summary disclosure and remain isolated from faithful full-text TTS (`004`).

## Assumptions

- All P0 specifications (`001`–`006`) are implemented and accepted before P1 `007` rollout begins.
- `CanonicalArticle.source_type` (introduced in `001`) is extended via backward-compatible Django expand-contract migration to add `newsletter`, `pdf`, and `epub`.
- Readium Swift Toolkit (BSD-3-Clause) is the primary candidate for native iOS/iPadOS EPUB parsing/CFI/rendering and will be verified in a Phase 0 license & spike ADR before coding; Foliate.js (MIT) may be referenced for CFI/pagination algorithms where compatible.
- Google Gmail OAuth restricted-scope verification is decoupled from Newsletter Forwarding so Cloudflare Email Routing ships first without blocking on Google's CASA review timeline.
