# Implementation Plan: Extended Ingestion Sources, Podcasts, Knowledge Exports & EPUB (P1 Post-MVP)

**Branch**: `007-extended-sources-and-epub` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/007-extended-sources-and-epub/spec.md` and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Extend ReaderPod post-MVP (P1) with six modular, independently gated capabilities built on top of P0 `001`–`006`: (1) inbound Newsletter Forwarding via Cloudflare Email Routing/Sending + optional Gmail OAuth sync, (2) import-only Safari/Chrome/Firefox desktop browser extensions, (3) DRM-free PDF import with `PDFKit` + reflowed `pdf_v1_*` reading, (4) demand-prioritized knowledge exports (Obsidian, Notion, Readwise, Quote Cards, Send-to-Kindle), (5) native podcast transcript sync + optional Pro-gated AI Dual-Host Podcast (strictly separate from faithful TTS), and (6) DRM-free EPUB 2/3 reading with TOC, dynamic pagination, and bidirectional EPUB CFI <-> `epub_v1_*` locator bridge using strictly license-compatible libraries (e.g., Readium Swift Toolkit BSD-3-Clause) and prohibiting skeuomorphic macOS page-curl.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI + `PDFKit` + `AVFoundation` (iOS 26 / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Email Workers, Queues, Workflows, and Manifest V3 / Safari Web Extension)

**Primary Dependencies (Aligned with ADRs 0001–0005 + P1 Candidates Requiring Phase 0 ADR)**:
- **Newsletter & Email (`infra/`, `backend/`)**: **Cloudflare Email Routing** (inbound Email Worker) + **Cloudflare Email Sending** (confirmation/Send-to-Kindle, ADR 0004); optional **Google Gmail REST API** (`gmail.readonly`, gated behind Google CASA/scope verification).
- **Browser Extensions (`extensions/`)**: Shared TypeScript Manifest V3 core (`chrome` / `firefox` targets) + Xcode **Safari Web Extension** wrapper; strictly import-only UI (popup for tags/note + active-tab DOM capture on explicit user click).
- **PDF Engine (`backend/`, `ios/`)**: Server-side Python PDF text/outline extractor candidate (`pypdf` / `pymupdf` license-verified in Phase 0 ADR — prefer Apache/BSD/MIT `pypdf`/`pdfplumber` over AGPL `PyMuPDF` to uphold zero-copyleft compliance); native Apple `PDFKit` on iOS/iPadOS.
- **PKM & Export Connectors (`backend/`, `ios/`)**: Official Notion REST API (OAuth), Readwise Highlights API v2, native iOS FileProvider/iCloud Drive Markdown writer for Obsidian, SwiftUI `ImageRenderer` for Quote Cards, Cloudflare Email Sending for Send-to-Kindle.
- **Podcast & AI Dual-Host (`ios/`, `backend/`, `infra/`)**: Native `AVPlayer` + `MPNowPlayingInfoCenter` synced to `TranscriptDocument`; optional AI Dual-Host script generation via **Cloudflare AI Gateway (`/compat`)** (`openai` SDK, ADR 0004) + TTS provider abstraction orchestrated by **Cloudflare Workflows**.
- **EPUB Engine (Phase 0 License & Spike ADR Required)**: Primary candidate **Readium Swift Toolkit** (BSD-3-Clause, native Swift, EPUB 2/3 + CFI + dynamic pagination); **Foliate.js** (MIT) as algorithmic reference only. **Strictly Prohibited**: copying AGPL/GPL code from Anx Reader, Readest, or PyMuPDF.

**Storage**: PlanetScale for Postgres (extended `CanonicalArticle.source_type` + Zone B/C metadata tables for aliases, encrypted tokens, document assets, export logs, AI podcast episodes) + Cloudflare R2 (`private/<user_id>/newsletters/`, `private/<user_id>/pdfs/`, `private/<user_id>/epubs/`, `private/<user_id>/ai-podcasts/`) + local `GRDB.swift` App Group SQLite WAL cache.

**Testing**: `pytest` + `pytest-django` (Email Worker webhook/SPF validation, tracking-pixel sanitizer, PDF/EPUB DRM & zip-bomb rejection, Notion/Readwise idempotency & revocation, AI podcast quota & Zone C isolation); Swift Testing / `XCTest` (CFI <-> `epub_v1_*` round-trip, `PDFKit` fallback, `AVPlayer` transcript offset sync, Quote Card snapshot tests); browser extension E2E save tests on Chrome, Firefox, and Safari.

**Target Platform**: Native iOS & iPadOS (single shared Swift project), Cloudflare-first backend (zero AWS), plus import-only desktop browser extensions (Safari/Chrome/Firefox). Standalone web reader and macOS page-curl remain explicitly prohibited.

**Performance Goals**: Newsletter ingestion to `Inbox` < 15s p95; browser extension save confirmation < 1s; EPUB dynamic pagination recalculation on font-size change < 300ms with 0 CFI/locator drift; measure real PDF/EPUB memory footprint and AI dual-host per-episode cost before locking production quotas.

**Constraints**: P1 MUST NOT block P0 (`001`–`006`); zero copyleft/AGPL code copying; zero paywall bypassing; zero DRM removal; zero AWS services; zero extra primary tabs beyond `Discover`/`Inbox`/`Queue`/`Search`; every extended source requires its own License/ToS verification record before GA.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Strictly P1 post-MVP; preserves 4-entrypoint navigation (`Inbox`/`Queue`/`Discover`/`Search`); EPUB is supplementary; macOS skeuomorphic page-curl explicitly prohibited. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Desktop browser extensions are strictly import-only entrypoints (never a web reader); PDF/EPUB/Podcast readers live in the shared native iOS/iPadOS Swift project. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Extends unified locator protocol cleanly (`pdf_v1_p<page>_<pos>_<hash8>`, `epub_v1_<spine>_<pos>_<hash8>` <-> EPUB CFI, `trn_v1_*`); AI Dual-Host Podcast explicitly separated from faithful TTS (`004`). |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Newsletters, browser-captured DOMs, PDFs, EPUBs, and AI podcasts isolated strictly in Zone C (`private/<user_id>/`); DRM-protected PDFs/EPUBs rejected; OAuth/API tokens encrypted and revocable; Send-to-Kindle never redistributes unauthorized paywalled text. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Downloaded PDFs, EPUBs, and newsletters remain readable offline; Dynamic Type, VoiceOver, Dark/Sepia/Pure-Black, and Reduce Motion supported across PDF/EPUB readers; real cost/memory baselines measured. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Uses Cloudflare Email Routing/Sending, Workers, Queues, Workflows, R2, AI Gateway, PlanetScale Postgres, Django Ninja, `GRDB.swift`; zero AWS; Phase 0 ADRs required for PDF Python library & Readium Swift Toolkit license/integration verification. |

## Project Structure

### Documentation (this feature)

```text
specs/007-extended-sources-and-epub/
├── spec.md                            # Feature specification (P1 Post-MVP)
├── plan.md                            # This file
├── data-model.md                      # Extended Postgres + R2 + GRDB schema
├── contracts/
│   └── extended-sources-api.yaml      # OpenAPI 3.1 REST & Email Worker contract (Django Ninja)
└── tasks.md                           # Phased, user-story-sliced P1 tasks
```

### Source Code (target repository layout)

```text
extensions/
├── shared/                            # TypeScript Manifest V3 import-only popup + active-tab DOM capture
├── chrome/                            # Chrome MV3 manifest & build
├── firefox/                           # Firefox MV3 manifest & build
└── safari/                            # Xcode Safari Web Extension wrapper

ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           ├── Documents/             # PDF & EPUB metadata, CFI <-> epub_v1_* locator bridge, offline file cache
│           ├── Audio/                 # NativePodcastPlayer (AVPlayer + TranscriptDocument sync + ad-offset calibration)
│           └── Exports/               # ObsidianVaultExporter, QuoteCardRenderer
└── Apps/
    └── ReaderPodApp/
        └── SharedUI/
            ├── Documents/             # PDFReaderView (PDFKit + reflow toggle), EPUBReaderView (TOC + dynamic pagination)
            ├── Audio/                 # PodcastTranscriptPlayerView, AiDualHostPodcastSheet (with explicit disclosure)
            └── Settings/              # NewsletterAliasView, GmailSyncView, BrowserTokensView, IntegrationsView

backend/
└── apps/
    ├── newsletters/                   # NewsletterAlias, CF Email Worker ingest endpoint, Gmail OAuth sync, pixel stripper
    ├── documents/                     # PDF & EPUB upload/validation, DRM/zip-bomb guard, text/TOC/CFI extractor
    ├── exports/                       # Notion, Readwise, Send-to-Kindle connectors, encrypted token vault, delivery log
    ├── audio/                         # Extended with AiPodcastEpisode workflow trigger, quota guard, Zone C caching
    └── accounts/                      # BrowserExtensionToken issuance & revocation

infra/
├── workers/
│   └── newsletter-inbound.ts          # Cloudflare Email Routing Worker (SPF/DKIM check -> Queue -> Django ingest)
└── workflows/
    ├── document-ingestion.ts          # Cloudflare Workflow: PDF/EPUB virus/DRM check -> text/TOC extraction -> R2
    ├── pkm-export-sync.ts             # Cloudflare Queue/Workflow: Notion/Readwise/Kindle idempotent export with backoff
    └── ai-dual-host-podcast.ts        # Cloudflare Workflow: grounded script (CF AI Gateway) -> dual-voice TTS -> Zone C R2
```

## Phase 0 License & Compliance Gates (Required Before Implementation)

1. **ADR 0006 (PDF & EPUB Library License Audit)**: Confirm permissive licensing (`BSD`/`MIT`/`Apache-2.0`) for Python PDF extraction (`pypdf` / `pdfplumber` — explicitly excluding AGPL `PyMuPDF`) and native Swift EPUB engine (`Readium Swift Toolkit` BSD-3-Clause — explicitly excluding AGPL/GPL Anx Reader & Readest).
2. **Gmail OAuth Compliance Record**: Document Google API Services User Data Policy & CASA requirements; decouple Cloudflare Email Routing launch so Gmail sync enables only after Google verification passes.
3. **External Connector ToS Records**: Record API terms, rate limits, and revocation compliance for Notion API, Readwise API, and Amazon Send-to-Kindle before enabling each connector.

## Complexity Tracking

No Constitution violations requiring exception justification. All P1 features remain cleanly isolated behind feature flags and Phase 0 license/ToS gates so they never compromise P0 delivery.
