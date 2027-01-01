# Implementation Plan: Native Long-Form Reader, Original/Translated TTS & Audio Locator

**Branch**: `004-native-reader-audio-and-locator` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/004-native-reader-audio-and-locator/spec.md`, Constitution v1.1.0, and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver ReaderPod's native iOS & iPadOS long-form reading experience (typography, 4 themes, on-demand reading fonts, Dynamic Type, VoiceOver, Reduce Motion, TOC, in-article search, image zoom, More Like This, and locator-bound highlights/notes/Notebook) paired with an independent **Original TTS** and **Translated TTS** audio subsystem built behind a pluggable `TTSProvider` interface, on-demand segmented synthesis via Cloudflare Queues/Workflows, Zone-isolated Cloudflare R2 audio caching, bidirectional `locator_id` text-audio sync, background `AVAudioSession` playback, `MPNowPlayingInfoCenter` controls, and per-user quota & cost telemetry.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 Liquid Glass / iPadOS 26, selective UIKit/TextKit for precision text selection & pinch-zoom); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workers/Workflows)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (`ScrollView`, `LazyVStack`, `ScrollPosition` bound to `locator_id`), selective `UITextView`/TextKit 2 for multi-block text selection & highlight rects, `AVFoundation` (`AVQueuePlayer`, `AVAudioSession`), `MediaPlayer` (`MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`), **`GRDB.swift`** (SQLite WAL + FTS5 for offline annotations, reading preferences, and audio cache metadata), **Clerk iOS SDK**, **RevenueCat** (StoreKit 2 entitlement UI), **PostHog iOS SDK** (latency/playback/crash telemetry).
- **Backend (`backend/`)**: Python + **Django + Django Ninja** (`apps/audio/` for TTS orchestration, `TTSProvider` adapters, R2 signed URLs, quotas & telemetry; `apps/library/` for annotations, Notebook, reading progress, and related articles), **Clerk JWKS JWT verification**, **PostHog Django Middleware**.
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres**, **Cloudflare Containers + Workers**, **Cloudflare R2** (Zone A authorized vs. Zone C per-user private audio segments), **Cloudflare Queues + Workflows** (segmented async TTS synthesis, retries, cancellation, DLQ).
- **Unverified Candidates (Isolated Behind Interfaces — Require Phase 0 Spike + ADR)**:
  - **TTS Provider**: Candidate evaluation across Google Chirp 3, OpenAI TTS, Azure Neural TTS, ElevenLabs, and CF Workers AI TTS — evaluated independently for `en` + `zh-Hans` naturalness, word/block timestamp support, streaming/segment latency, and post-credit per-million-char cost (never assuming Google GenAI App Builder credits apply).
  - **Optional Reading Fonts**: Literata, Geist, Inter, Source Han Serif/Sans, LXGW WenKai — verified for SPDX license, CJK/Latin glyph coverage, and on-demand CDN/R2 delivery; Apple system fonts (`SF Pro`, `PingFang`, `New York`) use native system APIs exclusively.

**Storage**: PlanetScale for Postgres (`Annotation`, `AudioTrack`, `AudioSegment`, `AudioPlaybackQueueItem`, `TTSUsageLedger`, `ReadingPreferences`) + Cloudflare R2 (`public-audio/...` vs. `private/<user_id>/audio/...`) + local `GRDB.swift` SQLite WAL + FTS5 and local file-system audio segment cache with LRU eviction.

**Testing**: `pytest` + `pytest-django` (Django Ninja contract tests, mock `TTSProvider` failure/retry/cancel tests, Zone A/C audio isolation tests, quota enforcement tests); Swift Testing / `XCTest` (locator-to-audio sync state machine, `GRDB.swift` offline annotation CRUD & FTS5 search) + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS).

**Performance Goals**: Smooth continuous vertical scroll on long-form articles (5,000–15,000 words); measure real baselines (`SC-005`) for first-audio-segment latency (p50/p95), per-article TTS cost, local audio cache footprint, and reader memory consumption on real English long-form articles before locking production SLAs.

**Constraints**: Full offline reading and offline highlight/note editing; zero AWS services; strict Zone A/B/C isolation; zero fabricated "More Like This" items; strict 4-tab primary navigation (Notebook in secondary entrypoint; Reader/Audio/Annotations inside content detail).

**Scale/Scope**: P0 MVP supporting 100 -> 10,000 active users with strict per-user TTS quotas and R2 cache deduplication to control variable audio synthesis costs.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Continuous vertical scrolling; Notebook in secondary entrypoint (4 primary tabs preserved); SwiftUI-first + selective TextKit; system fonts via Apple APIs + optional fonts on demand; zero EPUB pagination/page-curl. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared `ReaderPodCore` audio state machine, locator mapper, and annotation store; dedicated iPhone (mini-player, sheets) and iPad (wide reading column, keyboard shortcuts, AI side panel harmony) adapters. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Highlights, notes, bookmarks, reading progress, and TTS timestamp cues all bind to canonical `blk_v1_*` / `trn_v1_*` `locator_id` values; Original and Translated TTS tracked independently. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Zone B user annotations scoped by `user_id`; Zone C private article audio isolated under `r2://private/<user_id>/audio/...` with short-lived signed URLs; RevenueCat server-side quota enforcement with no user data loss on downgrade/offline. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Offline-first reading & annotation queueing; 4 themes, Dynamic Type, VoiceOver, Reduce Motion; real candidates only for "More Like This"; real latency/cost/memory baselines recorded before SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Django Ninja + PlanetScale Postgres + Cloudflare Containers/Workers/R2/Queues/Workflows + GRDB.swift + Clerk + RevenueCat + PostHog; zero AWS; `TTSProvider` candidates isolated for Phase 0 benchmark + ADR. |

## Project Structure

### Documentation (this feature)

```text
specs/004-native-reader-audio-and-locator/
├── spec.md                       # Feature specification
├── plan.md                       # This file
├── data-model.md                 # PlanetScale Postgres + R2 + GRDB schema
├── contracts/
│   └── reader-audio-api.yaml     # OpenAPI 3.1 REST contract (Django Ninja)
└── tasks.md                      # Phased user-story-sliced tasks
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           ├── Reader/           # ReadingPreferences, FontDownloadManager, LocatorScrollMapper, TOCBuilder, InArticleSearch
│           ├── Annotations/      # Highlight/Note/Bookmark models, GRDB offline store & sync queue
│           └── Audio/            # AudioPlaybackController (AVQueuePlayer), AudioSessionManager, NowPlayingBridge, LocatorAudioSyncEngine, LocalAudioCache
└── Apps/
    └── ReaderPodApp/
        ├── SharedUI/
        │   ├── Reader/           # LongFormReaderView, BlockRenderer, TypographyPopover, TOCSheet, InArticleSearchBar, ImageZoomSheet, MoreLikeThisFooter
        │   ├── Annotations/      # SelectionActionMenu, HighlightNoteSheet, NotebookView (secondary entrypoint)
        │   └── Audio/            # AudioMiniPlayerBar, FullAudioPlayerSheet, VoicePickerSheet, PlaybackQueueSheet
        ├── iPhone/               # Compact reader chrome, bottom mini-player, Notebook secondary drawer entrypoint
        └── iPad/                 # Adaptive reading width, keyboard shortcuts, Notebook sidebar secondary item

backend/
└── apps/
    ├── library/
    │   ├── annotations.py        # Annotation CRUD, Notebook queries, idempotent sync
    │   └── related.py            # Honest "More Like This" candidate resolver
    └── audio/
        ├── models.py             # AudioTrack, AudioSegment, AudioPlaybackQueueItem, TTSUsageLedger
        ├── providers/
        │   ├── base.py           # Narrow TTSProvider protocol (synthesize_segment, list_voices, cost_report)
        │   └── mock.py           # Deterministic local/test TTSProvider
        ├── service.py            # Segmented TTS orchestration, 003 translation coordination, R2 Zone A/C cache, quota guard
        └── api.py                # Django Ninja endpoints matching reader-audio-api.yaml

infra/
└── workflows/
    └── tts-synthesis.ts          # Cloudflare Queue consumer + Workflow for segmented TTS, retries, cancellation & DLQ
```

## Complexity Tracking

No Constitution violations requiring exception justification. TTS vendor selection and optional font licensing are explicitly deferred to Phase 0 spike + ADR behind narrow interfaces (`TTSProvider`, `FontDownloadManager`) so core reader, locator, annotation, and audio playback architecture can proceed without vendor lock-in.

### Article identity and the Now Playing return path

Keep source labels, portraits and article artwork separate. Carry the existing Discover cover into the in-memory reader item and use the existing artwork resolver from the player. Reuse native navigation and the existing playback session; do not fetch a second image record, save a preview, change audio, or change a backend contract.

### Audio admission presentation follow-up (#1100)

Reuse the shared `EdgeQuotaError` decoder with an audio-only strict entry, preserving #1099 reader AI and regular translation behavior. The Core `AudioPlaybackFailure` presentation owner maps known account evidence, explicit 401/403 and unknown 402 to typed actions; use the existing account-scoped verification and sign-in route. Extend the current audio controller, reader entry, native failure alert, picker and settings preview rather than introducing a new playback, subscription or error owner. Preserve synthesis decisions, authorization, direct media, prefetch and existing fallback mechanics. Rejected prefetch results must stay typed rather than trigger another denied request. Extend the generated project and existing transport tests, localize existing surfaces, and perform the verification plan before protected review.
