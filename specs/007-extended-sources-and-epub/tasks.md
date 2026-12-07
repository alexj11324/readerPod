---
description: "Actionable, user-story-sliced P1 post-MVP implementation tasks for 007-extended-sources-and-epub"
---

# Tasks: Extended Ingestion Sources, Podcasts, Knowledge Exports & EPUB (P1 Post-MVP)

**Input**: Design documents from `/specs/007-extended-sources-and-epub/` and accepted ADRs `0001`–`0005`
**Prerequisites**: P0 specs (`001`–`006`) accepted; Phase 0 license & ToS verification gates completed

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Newsletters & Gmail, `US2` Browser Extensions, `US3` PDF Import, `US4` Knowledge Exports, `US5` Podcast Sync & AI Dual-Host, `US6` EPUB Reader)

---

## Phase 0: License, ToS & Schema Compliance Gates (Blocking Prerequisites)

**Purpose**: Complete mandatory license/ToS reviews and backward-compatible schema migrations before enabling any P1 source or library.

- [ ] T001 Author `docs/adr/0006-p1-pdf-epub-and-connector-licenses.md` verifying permissive licenses (BSD-3-Clause Readium Swift Toolkit, MIT Foliate.js algorithmic reference, Apache/BSD Python PDF parser; explicitly excluding AGPL/GPL Anx Reader, Readest, PyMuPDF) and API ToS for Gmail, Notion, Readwise, and Send-to-Kindle
- [ ] T002 Implement backward-compatible expand-contract Django migrations adding `newsletter`/`pdf`/`epub` `source_type` values and new P1 models (`NewsletterAlias`, `GmailConnection`, `BrowserExtensionToken`, `DocumentAsset`, `ExportIntegration`, `ExportDeliveryLog`, `AiPodcastEpisode`) in `backend/apps/`
- [ ] T003 [P] Extend `006`'s `account-erasure.ts` Cloudflare Workflow and Django purge service to include all `007` Zone B tables and Zone C R2 prefixes (`newsletters/`, `pdfs/`, `epubs/`, `ai-podcasts/`)
- [ ] T004 [P] Add `GRDB.swift` local migrations (`local_document_assets`, `local_epub_locator_map`, `local_podcast_offsets`, `local_ai_podcast_episodes`) in `ios/Packages/ReaderPodCore/Sources/Storage/ExtendedSourcesMigrations.swift`

**Checkpoint**: Compliance gates signed off and schemas migrated without impacting P0.

---

## Phase 1: User Story 1 — Newsletter Forwarding & Optional Gmail OAuth Sync (Priority: P1)

### Tests for User Story 1
- [ ] T005 [P] [US1] Backend tests for Cloudflare Email Worker payload ingestion, SPF/DKIM checks, tracking-pixel removal, sender blocklist, alias rotation, double-opt-in confirmation handling, Zone C isolation, and Gmail OAuth revocation/token purge in `backend/apps/newsletters/tests/test_newsletters.py`

### Implementation for User Story 1
- [ ] T006 [US1] Implement `NewsletterAlias` provisioning/rotation/blocklist endpoints (`GET/POST /v1/newsletters/alias`, `POST /v1/newsletters/alias/blocked-senders`), inbound ingest endpoint (`POST /v1/internal/newsletters/inbound`), and HTML sanitizer/tracking-pixel stripper in `backend/apps/newsletters/`
- [ ] T007 [P] [US1] Implement Cloudflare Email Routing Worker (`infra/workers/newsletter-inbound.ts`) forwarding validated inbound newsletters to Cloudflare Queue -> Django ingest, plus Cloudflare Email Sending confirmation helper
- [ ] T008 [US1] Implement optional Gmail OAuth (`GET/POST/DELETE /v1/newsletters/gmail`) with encrypted refresh-token vault, incremental `historyId` polling via Cron/Workflow, and graceful revocation handling (feature-flagged pending Google CASA approval) in `backend/apps/newsletters/gmail.py`
- [ ] T009 [P] [US1] Implement Newsletter Forwarding & Gmail Sync Settings UI on iPhone and iPad in `ios/Apps/ReaderPodApp/SharedUI/Settings/NewsletterSettingsView.swift`

**Checkpoint**: Newsletters forwarded via Cloudflare Email Routing land cleanly in Zone C `Inbox`.

---

## Phase 2: User Story 2 — Desktop Browser Import Extensions (Safari, Chrome & Firefox) (Priority: P1)

### Tests for User Story 2
- [ ] T010 [P] [US2] Contract and isolation tests for `GET/POST/DELETE /v1/extensions/tokens` and `POST /v1/extensions/imports` verifying import-only token scope, idempotency, and strict Zone C isolation for `authorized_dom` captures in `backend/apps/accounts/tests/test_browser_extensions.py`

### Implementation for User Story 2
- [ ] T011 [US2] Implement import-only `BrowserExtensionToken` issuance/revocation and `POST /v1/extensions/imports` endpoint in `backend/apps/accounts/extension_tokens.py` and `backend/apps/extraction/extension_ingest.py`
- [ ] T012 [P] [US2] Build shared TypeScript Manifest V3 import-only extension core (URL save, tags/note, explicit user-triggered active-tab DOM capture) targeting Chrome (`extensions/chrome/`), Firefox (`extensions/firefox/`), and Safari Web Extension (`extensions/safari/`)
- [ ] T013 [P] [US2] Add Connected Browser Extensions management & token revocation screen in `ios/Apps/ReaderPodApp/SharedUI/Settings/BrowserExtensionsView.swift`

**Checkpoint**: Safari, Chrome, and Firefox extensions save URLs and authorized DOMs cleanly into `Queue`.

---

## Phase 3: User Story 3 — DRM-Free PDF Import & Dual Reading Modes (Priority: P2)

### Tests for User Story 3
- [ ] T014 [P] [US3] PDF ingestion tests covering clean multi-page text PDFs (`pdf_v1_p<page>_*` locators + TOC), scanned image-only fallback (`has_text_layer=false`), DRM/password rejection (`unsupported_drm_pdf`), and 50 MB size limit enforcement in `backend/apps/documents/tests/test_pdf_import.py`

### Implementation for User Story 3
- [ ] T015 [US3] Implement `POST /v1/documents/uploads`, `POST /v1/documents/{id}/complete`, `GET /v1/documents/{id}`, and license-compliant PDF text/outline extractor in `backend/apps/documents/pdf_service.py`
- [ ] T016 [P] [US3] Wire Cloudflare Workflow (`infra/workflows/document-ingestion.ts`) for async PDF magic-byte/DRM validation and R2 Zone C extraction
- [ ] T017 [P] [US3] Implement native `PDFReaderView` (`PDFKit` original layout + reflowed `pdf_v1_*` text/translation/highlight toggle + scanned-PDF notice) in `ios/Apps/ReaderPodApp/SharedUI/Documents/PDFReaderView.swift`

**Checkpoint**: DRM-free PDFs import and read cleanly in both `PDFKit` and reflowed modes on iPhone & iPad.

---

## Phase 4: User Story 4 — Knowledge Exports (Obsidian, Notion, Readwise, Quotes, Kindle) (Priority: P2)

### Tests for User Story 4
- [ ] T018 [P] [US4] Connector idempotency, rate-limit retry, credential revocation, and Send-to-Kindle paywall-redistribution guard tests in `backend/apps/exports/tests/test_connectors.py`

### Implementation for User Story 4
- [ ] T019 [US4] Implement `GET /v1/exports/integrations`, `PUT/DELETE /v1/exports/integrations/{provider}`, `POST /v1/exports/integrations/{provider}/trigger`, and encrypted connector adapters (Notion OAuth, Readwise API v2, Send-to-Kindle via Cloudflare Email Sending) in `backend/apps/exports/`
- [ ] T020 [P] [US4] Wire Cloudflare Queue/Workflow (`infra/workflows/pkm-export-sync.ts`) for idempotent background highlight/note sync with exponential backoff
- [ ] T021 [P] [US4] Implement local `ObsidianVaultExporter` (Files/iCloud Drive Markdown + YAML frontmatter + `locator_id` deep links) and native SwiftUI `QuoteCardRenderer` (`ImageRenderer` + share sheet) in `ios/Packages/ReaderPodCore/Sources/Exports/`

**Checkpoint**: Highlights and articles export idempotently across PKM tools, Quote Cards, and Kindle.

---

## Phase 5: User Story 5 — Native Podcast Transcript Sync & Optional AI Dual-Host Podcast (Priority: P2)

### Tests for User Story 5
- [ ] T022 [P] [US5] Backend tests for `POST/GET /v1/audio/ai-podcasts` enforcing Pro entitlement (`403`), monthly quota (`429`), Zone C R2 isolation, and mandatory non-faithful-reading `disclosure_label` in `backend/apps/audio/tests/test_ai_podcast.py`
- [ ] T023 [P] [US5] Swift Testing suite for `NativePodcastPlayer` transcript segment tracking and dynamic-ad timestamp offset calibration in `ios/Packages/ReaderPodCore/Tests/PodcastSyncTests.swift`

### Implementation for User Story 5
- [ ] T024 [US5] Implement `NativePodcastPlayer` (`AVPlayer` + `MPNowPlayingInfoCenter` + live `trn_v1_*` segment highlighting + tap-to-seek + manual `±` offset calibration) in `ios/Packages/ReaderPodCore/Sources/Audio/NativePodcastPlayer.swift` and `ios/Apps/ReaderPodApp/SharedUI/Audio/PodcastTranscriptPlayerView.swift`
- [ ] T025 [US5] Implement optional Pro-gated AI Dual-Host Podcast endpoints (`POST/GET /v1/audio/ai-podcasts`), Cloudflare Workflow (`infra/workflows/ai-dual-host-podcast.ts` via CF AI Gateway `/compat` + dual-voice TTS), and `AiDualHostPodcastSheet` with persistent non-faithful-reading disclosure banner

**Checkpoint**: Native podcast transcript sync works smoothly and optional AI Dual-Host Podcast stays cleanly isolated from faithful TTS (`004`).

---

## Phase 6: User Story 6 — DRM-Free EPUB Reading with TOC, Dynamic Pagination & CFI/Locator Bridge (Priority: P3)

### Tests for User Story 6
- [ ] T026 [P] [US6] EPUB ingestion & security tests covering EPUB 2/3 TOC & spine parsing, DRM rejection (`META-INF/encryption.xml`), zip-bomb ratio protection, and bidirectional EPUB CFI <-> `epub_v1_*` locator mapping in `backend/apps/documents/tests/test_epub_import.py`
- [ ] T027 [P] [US6] Swift Testing suite verifying CFI <-> `epub_v1_*` locator preservation across font-size, theme, and orientation changes on iPhone and iPad in `ios/Packages/ReaderPodCore/Tests/EpubLocatorTests.swift`

### Implementation for User Story 6
- [ ] T028 [US6] Implement server-side EPUB validation, zip-bomb/DRM guard, TOC/spine extraction, and `locators-v1.json` CFI bridge generator in `backend/apps/documents/epub_service.py`
- [ ] T029 [US6] Integrate license-verified **Readium Swift Toolkit** (BSD-3-Clause) and implement native `EPUBReaderView` (TOC sheet, dynamic pagination, Light/Dark/Sepia/Pure-Black themes, Dynamic Type, VoiceOver, Reduce Motion, unified highlights/notes/translation/TTS/sync, zero macOS page-curl) in `ios/Apps/ReaderPodApp/SharedUI/Documents/EPUBReaderView.swift`

---

## Phase 7: P1 Acceptance, Compliance Audit & Converge

- [ ] T030 Execute real iPhone & iPad acceptance across all enabled P1 sources (live Cloudflare Email Routing newsletter, Safari/Chrome/Firefox extension save, real text & scanned PDF, Notion/Readwise/Obsidian/Quote/Kindle export, native podcast offset sync, AI dual-host disclosure check, and DRM-free/DRM-rejected EPUB fixtures); verify zero regression to P0 4-tab navigation and performance
- [ ] T031 Run `/speckit-converge` and verify all Phase 0 License/ToS records are linked before merging P1 PRs
