---
description: "Actionable, user-story-sliced implementation tasks for 004-native-reader-audio-and-locator (aligned with ADRs 0001-0005)"
---

# Tasks: Native Long-Form Reader, Original/Translated TTS & Audio Locator

**Input**: Design documents from `/specs/004-native-reader-audio-and-locator/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/reader-audio-api.yaml`

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Native Reader & Typography, `US2` Highlights/Notes/Notebook, `US3` Original & Translated TTS, `US4` Bidirectional Audio Locator & Background Media)

---

## Phase 1: Phase 0 Spikes & Foundational Data Layer

**Purpose**: Establish PlanetScale Postgres models, `TTSProvider` narrow interface, R2 Zone A/C audio storage adapter, and local `GRDB.swift` tables for reader preferences, annotations, and audio cache.

- [ ] T001 Execute Phase 0 TTS provider & optional font spike (benchmark candidate TTS providers on `en` + `zh-Hans` naturalness, word/block timestamps, first-segment latency, and post-credit USD/1M-char cost; verify optional reading font SPDX licenses) and record decision in `docs/adr/`
- [ ] T002 Implement Django models & migrations for `ReadingPreferences`, `Annotation`, `AudioTrack`, `AudioSegment`, `AudioPlaybackQueueItem`, and `TTSUsageLedger` in `backend/apps/library/models.py` and `backend/apps/audio/models.py`
- [ ] T003 [P] Implement narrow `TTSProvider` protocol (`synthesize_segment`, `list_voices`, timeouts, retries, cancellation, cost telemetry) and deterministic `MockTTSProvider` in `backend/apps/audio/providers/`
- [ ] T004 [P] Implement Zone A/C R2 audio storage adapter with short-lived user-bound signed URLs (`r2://private/<user_id>/audio/...` vs. authorized public cache) in `backend/apps/audio/storage.py`
- [ ] T005 [P] Add `GRDB.swift` SQLite WAL + FTS5 migrations for `local_reading_preferences`, `local_annotations`, `local_annotations_fts`, `local_audio_tracks`, `local_audio_segments`, and `local_audio_queue` in `ios/Packages/ReaderPodCore/Sources/Storage/`

**Checkpoint**: Backend migrations, `TTSProvider` interface, R2 isolation adapter, and `GRDB.swift` schemas ready.

---

## Phase 2: User Story 1 — Native SwiftUI Long-Form Reader & Typography (Priority: P1)

### Tests for User Story 1
- [ ] T006 [P] [US1] Contract tests for `PATCH /v1/library/items/{item_id}/progress` and `GET /v1/articles/{article_id}/related` (honest empty fallback when no real candidates exist) in `backend/apps/library/tests/test_reader_endpoints.py`
- [ ] T007 [P] [US1] Swift Testing suite for `TOCBuilder`, `InArticleSearchEngine`, and `LocatorScrollMapper` (exact `locator_id` preservation across typography/theme/orientation changes) in `ios/Packages/ReaderPodCore/Tests/ReaderEngineTests.swift`

### Implementation for User Story 1
- [ ] T008 [US1] Implement Django Ninja endpoints `PATCH /v1/library/items/{item_id}/progress` and `GET /v1/articles/{article_id}/related` in `backend/apps/library/api.py` and `backend/apps/library/related.py`
- [ ] T009 [P] [US1] Implement `ReadingPreferencesStore`, system font (`SF Pro`/`PingFang`/`New York`) + on-demand `FontDownloadManager`, `TOCBuilder`, and `InArticleSearchEngine` in `ios/Packages/ReaderPodCore/Sources/Reader/`
- [ ] T010 [US1] Implement native SwiftUI `LongFormReaderView` (continuous vertical scroll, all `ContentBlock` types + `TranscriptDocument`, 4 themes `Light`/`Dark`/`Sepia`/`Pure-Black`, Dynamic Type, VoiceOver rotor, Reduce Motion, `TypographyPopover`, `TOCSheet`, `InArticleSearchBar`, `ImageZoomSheet`, and `MoreLikeThisFooter`) in `ios/Apps/ReaderPodApp/SharedUI/Reader/`
- [ ] T011 [P] [US1] Wire iPhone compact reader chrome and iPad adaptive reading column + keyboard shortcuts (`Cmd+F` in-article search, `Cmd+T` TOC, `Cmd+`/`Cmd-` font size) in `ios/Apps/ReaderPodApp/iPhone/` and `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Native SwiftUI long-form reader independently verifiable across 4 themes, Dynamic Type, VoiceOver, TOC, search, and image zoom on iPhone & iPad.

---

## Phase 3: User Story 2 — Highlights, Notes, Bookmarks & Notebook Secondary Entrypoint (Priority: P1)

### Tests for User Story 2
- [ ] T012 [P] [US2] Contract & tenant-isolation tests for `GET/POST/PATCH/DELETE /v1/library/items/{item_id}/annotations` and `GET /v1/notebook/annotations` (including `Idempotency-Key` dedup and locator validation) in `backend/apps/library/tests/test_annotations_contract.py`
- [ ] T013 [P] [US2] Swift Testing suite for offline `GRDB.swift` annotation CRUD, FTS5 Notebook search, and locator re-anchoring across `Original`/`Translated`/`Bilingual` toggles in `ios/Packages/ReaderPodCore/Tests/AnnotationStoreTests.swift`

### Implementation for User Story 2
- [ ] T014 [US2] Implement Django Ninja annotation CRUD, soft-delete tombstones, and Notebook search/filter endpoints in `backend/apps/library/annotations.py` and `backend/apps/library/api.py`
- [ ] T015 [P] [US2] Implement `AnnotationStore` (offline-first `GRDB.swift` + idempotent sync queue) in `ios/Packages/ReaderPodCore/Sources/Annotations/`
- [ ] T016 [US2] Implement precision text selection menu (Highlight, Note, Bookmark), inline highlight rendering anchored to `locator_id` + UTF-16 offsets, and `HighlightNoteSheet` in `ios/Apps/ReaderPodApp/SharedUI/Annotations/`
- [ ] T017 [US2] Implement `NotebookView` (search, filter by color/tag/article, tap-to-jump to `locator_id`) and wire strictly as a **secondary entrypoint** (iPhone profile/library drawer; iPad sidebar secondary section — preserving the 4 primary tabs) in `ios/Apps/ReaderPodApp/SharedUI/Annotations/`

**Checkpoint**: Highlights, notes, bookmarks, and Notebook work offline-first and preserve anchors across typography and language switches.

---

## Phase 4: User Story 3 — Independent Original TTS & Translated TTS with Pluggable Provider (Priority: P1)

### Tests for User Story 3
- [ ] T018 [P] [US3] Contract, R2 cache-hit, Zone C isolation, quota-exceeded (`429`), segment retry, and cancellation tests for `/v1/audio/*` endpoints in `backend/apps/audio/tests/test_audio_contract.py`

### Implementation for User Story 3
- [ ] T019 [US3] Implement segmented TTS orchestrator (block chunking, `003` translation segment coordination for Translated TTS, RevenueCat-backed quota guard, `TTSUsageLedger` telemetry, R2 Zone A/C cache lookup, per-segment retry, and cancellation) in `backend/apps/audio/service.py`
- [ ] T020 [US3] Implement concrete selected `TTSProvider` adapter (per Phase 0 ADR) behind `TTSProvider` protocol in `backend/apps/audio/providers/`
- [ ] T021 [US3] Implement Django Ninja endpoints (`GET /v1/audio/voices`, `POST /v1/audio/tracks`, `GET /v1/audio/tracks/{track_id}`, `POST .../retry`, `POST .../cancel`, `GET/PUT /v1/audio/queue`, `GET /v1/audio/quota`) in `backend/apps/audio/api.py`
- [ ] T022 [P] [US3] Wire Cloudflare Queue consumer + Workflow for segmented async TTS synthesis, bounded exponential backoff, cancellation checks, and DLQ in `infra/workflows/tts-synthesis.ts`
- [ ] T023 [P] [US3] Implement `LocalAudioCache` (LRU disk eviction for downloaded R2 segments) and `AudioQueueStore` in `ios/Packages/ReaderPodCore/Sources/Audio/`
- [ ] T024 [US3] Implement `AudioMiniPlayerBar`, `FullAudioPlayerSheet` (Original vs. Translated TTS toggle, voice picker, speed `0.75x`–`2.5x`, quota/error/retry banner), and `PlaybackQueueSheet` in `ios/Apps/ReaderPodApp/SharedUI/Audio/`

**Checkpoint**: Independent Original & Translated TTS synthesizes progressively, hits R2 cache on replay, enforces quotas, and supports retry/cancel.

---

## Phase 5: User Story 4 — Bidirectional `locator_id` Text-Audio Sync, Background Playback & Media Controls (Priority: P1)

### Tests for User Story 4
- [ ] T025 [P] [US4] Swift Testing suite for `LocatorAudioSyncEngine` (timestamp cue -> `locator_id` resolution, tap-paragraph-to-seek, Original <-> Translated `locator_id` handoff, and offline pause without blocking reader) in `ios/Packages/ReaderPodCore/Tests/LocatorAudioSyncTests.swift`

### Implementation for User Story 4
- [ ] T026 [US4] Implement `AudioPlaybackController` (`AVQueuePlayer` progressive segment streaming, speed control, queue advancement) and `LocatorAudioSyncEngine` in `ios/Packages/ReaderPodCore/Sources/Audio/`
- [ ] T027 [US4] Implement `AudioSessionManager` (`.playback` / `.spokenAudio`, interruption & route-change handling, exact `locator_id` + `offset_ms` persistence) and `NowPlayingBridge` (`MPNowPlayingInfoCenter` artwork/title/elapsed-time + `MPRemoteCommandCenter` play/pause/skip-15s/scrub/next) in `ios/Packages/ReaderPodCore/Sources/Audio/`
- [ ] T028 [US4] Wire active `locator_id` visual highlighting, smart auto-scroll with manual-scroll pause + "Jump to Audio" pill, tap-paragraph-to-seek, and iPad media keyboard shortcuts (`Space` play/pause, `Left`/`Right` skip 15s) in `ios/Apps/ReaderPodApp/SharedUI/Reader/` and `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Bidirectional text-audio sync, background playback, AirPods/lock-screen controls, and interruption recovery work seamlessly.

---

## Phase 6: Local Real Acceptance, Baselines & Converge

- [ ] T029 Execute real iPhone & iPad simulator/device verification across 10+ real English long-form articles: verify 4 themes, Dynamic Type (AX5), VoiceOver, Reduce Motion, TOC, search, image zoom, offline annotations/Notebook, Original (`en`) & Translated (`zh-Hans`) TTS, background playback, and lock-screen controls with screenshots/recordings
- [ ] T030 Measure and record real baselines (first-audio-segment latency p50/p95, per-article TTS cost, R2 cache hit rate, client memory footprint) in feature verification log and verify PostHog telemetry capture
- [ ] T031 Run `/speckit-analyze` and `/speckit-converge` to confirm zero spec-to-implementation drift before opening feature PR

- [x] Link #577, #578 and #579: apply publication-only source labels, use cover-first mini-player artwork, add native “Open Article”, and use the approved text-first author list.
- [ ] Verify independently on iPhone and iPad: start article A, open article B, use “Open Article”, and check A opens without changing elapsed playback. Repeat with an unsaved A, a cover and a no-cover item, then inspect the author list at default and accessibility text sizes.

### #1100 Audio admission presentation follow-up

- [x] Specify wire-preserving account, tier, quota and action interpretation; retain the shared #1099 decoder foundation and seven-language coverage.
- [x] Prepare the typed audio interpretation and presentation across the existing player, reader, picker and settings owners; prepare permanent Core/transport and app presentation regression cases.
- [ ] Reapply the provisional changes to actual protected main after #1099, verify final exact changes and all applicable source, contract, architecture and static gates.
- [ ] Run full actual Core TSan, affected App and existing audio/reader regression tests; exercise genuine transport refusals, existing fallback/direct audio, and actual native sign-in/verification/checkout actions without production account mutations.
- [ ] Complete D2 iPhone/iPad native matrix, accessibility audit, and independent exact binary review. Do not report complete or mark Ready until required evidence is satisfied.
