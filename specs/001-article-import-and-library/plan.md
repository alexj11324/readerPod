# Implementation Plan: Multi-Source Content Import & Unified Reading Library

**Branch**: `001-article-import-and-library` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/001-article-import-and-library/spec.md` and accepted ADRs [`0001`](../../docs/adr/0001-native-apple-platform-scope.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver ReaderPod's foundational P0 loop for multi-source content ingestion (web articles, X Articles/Posts/Threads, WeChat Official Accounts, YouTube, Apple Podcasts, Spotify Podcasts), Fetcher/Parser/Renderer separation with Transcript-First resolution and deterministic `locator_id` blocks, Matter-style `Inbox` / `Queue` / `Archive` library management (reorder, pin, filter, bulk actions, undo, offline FTS5 search), compliant RSS/author subscriptions, and strict three-zone privacy isolation across a single shared native iOS/iPadOS Swift project and a Cloudflare-first Python/Django + PlanetScale Postgres backend.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 Liquid Glass / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workers edge gateway)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (selective UIKit `SFSafariViewController` / Share Extension / TextKit / WebKit), **`GRDB.swift`** (SQLite WAL + FTS5 in shared App Group), **Clerk iOS SDK** (Apple / Google / Email OTP), **RevenueCat** (StoreKit 2), **PostHog iOS SDK** (analytics + crash/error tracking + dSYM).
- **Backend (`backend/`)**: Python + **Django + Django Ninja** (Django Admin + ORM + Migrations + async Pydantic REST API), **Clerk JWKS JWT verification**, **PostHog Django Middleware**, `openai` Python SDK routed through **Cloudflare AI Gateway (`/compat`)**.
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (`pgvector` + `vectorscale`, Cloudflare strategic partnership), **Cloudflare Containers + Workers**, **Cloudflare R2** (Zone A public vs. Zone C private content/transcripts/media), **Cloudflare Queues + Workflows + Cron Triggers**, **Cloudflare Email Sending**.
- **Content Acquisition**: **Firecrawl (Scrape + Alexandria)** primary for X/WeChat/YouTube/Podcasts & JS-heavy pages + open-source **Defuddle** (with Readability benchmarked) low-cost first pass for static web articles.
- **Open Audio Candidate (for STT Fallback only)**: **Google Chirp 3** vs. **Cloudflare Whisper Large V3 Turbo** (benchmarked on WER/CER, timestamps, speakers, and cost when transcripts are absent).

**Storage**: PlanetScale for Postgres (Zone A/B metadata, `LibraryItem`, `FeedSource`, `ImportJob`) + Cloudflare R2 (Zone A public vs. Zone C private canonical blocks & transcript JSONs) + local `GRDB.swift` SQLite WAL + FTS5 in iOS/iPadOS App Group container.

**Testing**: `pytest` + `pytest-django` (unit, Django Ninja contract, SSRF, Three-Zone isolation, and fixed-version parsing regression fixtures); Swift Testing / `XCTest` + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS). macOS, Android, Windows, Linux, and standalone Web reader are out of scope.

**Performance Goals**: Share Extension dismisses < 1s; measure real baselines (`SC-005`) across 20+ English long-form articles, WeChat, X, YouTube, and Podcast fixtures (extraction p50/p95 latency, local cold-open time, FTS5 search latency, per-item acquisition cost, R2 footprint) before locking production SLAs.

**Constraints**: Full offline readability & FTS5 search for saved content; zero paywall bypassing; strict Zone A/B/C isolation; SSRF & HTML sanitization; zero AWS services; no always-on polling bots; HTTP 200 != completeness.

**Scale/Scope**: P0 MVP supporting single-user to early-cohort scale (100 -> 10,000 active users, within Clerk free 10k MAU and Cloudflare/PlanetScale credit envelopes) with documented post-credit cost model.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Matter-First, Discover IA & Native Apple** | PASS | Strict 4-entrypoint navigation; Inbox & Queue remain clean vertical lists; SwiftUI-first + iOS 26 Liquid Glass; `SFSafariViewController` fallback; zero EPUB blockers. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared Swift project (`ReaderPodCore` + iPhone/iPad UI adapters); no Flutter/RN/KMP; no macOS/Android/Web abstractions. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Deterministic `blk_v1_<index>_<hash8>` and transcript segment locators (`data-model.md`); Transcript-First, STT-Fallback enforced (`ADR 0005`). |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Paywall bypass prohibited; explicit `access_state` classification; SSRF guard; Apple News+ non-equivalence; Zone A/B/C PlanetScale + R2 separation (`FR-008`). |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | `GRDB.swift` offline cache + FTS5 + offline Share Extension queue; fixed-version regression fixtures (`SC-001`, `FR-013`); baselines measured before SLAs (`SC-005`). |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | ADRs `0001`–`0005` lock GRDB.swift, Clerk, RevenueCat, PostHog, Django Ninja, PlanetScale Postgres, Cloudflare Containers/Workers/R2/Queues/Workflows/Email/AI Gateway, Firecrawl+Defuddle; zero AWS; STT candidate isolated for audio spike. |

## Project Structure

### Documentation (this feature)

```text
specs/001-article-import-and-library/
├── spec.md                       # Feature specification (updated 2026-12-07)
├── plan.md                       # This file (aligned with ADRs 0001-0005)
├── research.md                   # Candidate benchmarks & spike evidence
├── data-model.md                 # PlanetScale Postgres + R2 + GRDB schema
├── contracts/
│   └── article-import-api.yaml   # OpenAPI 3.1 REST contract (Django Ninja)
├── checklists/
│   └── requirements.md           # Requirements-quality checklist
├── tasks.md                      # Phased user-story-sliced tasks
├── analysis-report.md            # Cross-artifact consistency & traceability
└── verification-plan.md          # Real iPhone/iPad + Cloudflare verification
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/            # Shared iOS+iPadOS domain, locator, GRDB.swift SQLite+FTS5, Clerk/API client, offline queue
└── Apps/
    ├── ReaderPodApp/
    │   ├── iPhone/               # 4-entrypoint native TabView, Spotlight search
    │   ├── iPad/                 # NavigationSplitView, sidebar, keyboard shortcuts
    │   └── SharedUI/             # Queue/Inbox/Archive vertical lists, Reader shell, Transcript view, Safari fallback
    └── ShareExtension/           # Native Share Extension (tags/note + App Group GRDB offline queue)

backend/
├── readerpod/                    # Django settings, Django Ninja API router, Clerk JWKS auth, PostHog middleware
└── apps/
    ├── accounts/                 # User (clerk_user_id -> UUID), RevenueCat entitlement webhook
    ├── extraction/               # Fetcher router (Defuddle / Firecrawl), SSRF guard, Parser, Transcript-First, locator builder
    ├── library/                  # Inbox/Queue/Archive, reorder/pin/bulk, tags, search, Django Ninja endpoints
    └── ingestion/                # RSS/Atom feed registry, incremental fetch, backoff, dedup

infra/
├── workers/                      # Cloudflare Workers edge gateway
├── containers/                   # Cloudflare Containers Dockerfile for Django + PlanetScale Postgres
└── workflows/                    # Cloudflare Queues, Workflows & Cron Triggers
```

## Complexity Tracking

No Constitution violations requiring exception justification. All P0 technology selections are locked in ADRs `0001`–`0005`; only the STT fallback provider (Google Chirp 3 vs. Cloudflare Whisper Large V3 Turbo) remains open pending audio benchmark evidence.

## Joined reading lifecycle

Resolve actual operation receipts before reconciliation. Use the existing account-scoped save, article and sync stream. One transition applies to direct PATCH and sync. Position, status, history and Queue are distinct. Test both app and share-extension ingress against the [joined contract](../002-discover-and-cold-start/contracts/reading-lifecycle.md).

## Reuse of an existing readable save (#9)

After existing URL and extraction access checks, and only for inputs outside the existing wrapper adapters, use one read-only lookup against the canonical Library owner and existing content repository before origin work. A miss, a recognized wrapper, or an older backend without the internal lookup continues the existing resolver/extractor/import path. Reuse the saved canonical copy rather than querying the original site to guess whether it has changed. No new cache, alias table, public endpoint or migration.

## Confirm a readable article save (#354)

Use one existing web body verdict in the trusted Edge import and queued Django importer. An existing content pointer triggers only the authorized durable-body read (not a publisher retry). A first save of a readable stored article can be confirmed for its own authenticated Library item; already saved direct imports keep #9's existing fast path. No new migration, route, scope, data store, or paid fallback. Native work remains separate: commit the current same-owner body and import receipt before announcing completion; a pending import or denial stays explicit.

## #399 implementation

Use the existing shared approved policy projection in the Worker and Django, and its existing response/read-model envelope in the client. Remove former domain rules. Keep verified stored/offline content and the ordinary reader route. Fail closed on actual origin refusals before provider fallbacks. No policy file write, migration or new service.
