---
description: "Actionable, user-story-sliced implementation tasks for 003-cross-language-reading (aligned with Constitution v1.1.0 & ADRs 0001-0005)"
---

# Tasks: Cross-Language Discovery, Full Translation & Bilingual Reading

**Input**: Design documents from `/specs/003-cross-language-reading/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/translation-api.yaml`, `001` canonical `locator_id` blocks/transcripts, and `002` `DiscoverCard` schema

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Language Preferences & Auto-Detection, `US2` Discover Card Translation & Reveal, `US3` Reader Original/Full/Bilingual & Locator Preservation, `US4` Segmented Progressive Translation, Partial Retry & Permission-Scoped Cache)

---

## Phase 1: Foundational Schema, Cloudflare AI Gateway Provider & Storage (Blocking Prerequisites)

**Purpose**: Establish PlanetScale Postgres translation models, permission-scoped Zone A/C R2 storage adapter, narrow `TranslationProvider` over Cloudflare AI Gateway (`/compat`) + `openai` Python SDK, and `GRDB.swift` offline translation tables.

- [ ] T001 Extend `User` model (`preferred_read_lang`, `preferred_audio_lang`, `default_reader_mode`, `translate_discover_cards`) and implement `DiscoverCardTranslation`, `ArticleTranslationCache`, `TranslationJob`, and `TranslationQuotaLedger` models + migrations in `backend/apps/accounts/models.py` and `backend/apps/translation/models.py`
- [ ] T002 [P] Implement narrow `TranslationProvider` interface and Cloudflare AI Gateway (`/compat/chat/completions`) adapter using the official `openai` Python SDK with explicit timeout, retry, fallback, token usage extraction, and cost logging (zero LiteLLM) in `backend/apps/translation/provider.py`
- [ ] T003 [P] Implement permission-scoped R2 translation storage (`public-translations/...` for Zone A vs. `private/<user_id>/translations/...` for Zone C) with tenant-isolation enforcement in `backend/apps/translation/storage.py`
- [ ] T004 [P] Add `LanguagePreferences`, `ReaderDisplayMode`, `TranslatedBlock`, `TranslationJob`, and `GRDB.swift` offline cache tables (`local_translation_state`, `local_translated_blocks`) in `ios/Packages/ReaderPodCore/Sources/`

**Checkpoint**: Translation persistence, CF AI Gateway `/compat` provider, Zone A/C R2 storage, and iOS core models ready.

---

## Phase 2: User Story 1 — Language-Agnostic Preferences & Auto Source Detection (Priority: P1)

### Tests for User Story 1
- [ ] T005 [P] [US1] Contract tests for `GET /v1/users/me/language-preferences` and `PATCH /v1/users/me/language-preferences` verifying BCP-47 validation across `zh-Hans`, `en`, `ja`, `ko`, `es`, `fr` and no-op behavior when source == target in `backend/apps/translation/tests/test_language_preferences.py`

### Implementation for User Story 1
- [ ] T006 [US1] Implement Django Ninja endpoints `GET/PATCH /v1/users/me/language-preferences` in `backend/apps/translation/api.py`
- [ ] T007 [P] [US1] Implement `LanguageSettingsView` (preferred reading/audio language pickers, default reader mode, Discover card translation toggle) in `ios/Apps/ReaderPodApp/SharedUI/LanguageSettingsView.swift`

**Checkpoint**: Users can configure language-agnostic reading & audio preferences across iPhone and iPad.

---

## Phase 3: User Story 2 — Cross-Language Discover Cards with One-Tap Original Reveal (Priority: P1)

### Tests for User Story 2
- [ ] T008 [P] [US2] Contract & caching tests for `POST /v1/translations/discover-cards` verifying bounded batch limit (<= 20), Zone A cache hit on repeat requests, same-language skip, and graceful degradation on provider failure in `backend/apps/translation/tests/test_discover_card_translation.py`

### Implementation for User Story 2
- [ ] T009 [US2] Implement on-demand Discover card batch translator with Zone A caching and MT disclosure metadata (`POST /v1/translations/discover-cards`) in `backend/apps/translation/service.py` and `backend/apps/translation/api.py`
- [ ] T010 [P] [US2] Wire `DiscoverCardTranslationView` into `002`'s `DiscoverCardView` with source-language badge, MT disclosure label, and one-tap in-place original title/summary reveal in `ios/Apps/ReaderPodApp/SharedUI/DiscoverCardTranslationView.swift`

**Checkpoint**: Discover renders translated titles/summaries on demand with transparent disclosure and one-tap original reveal.

---

## Phase 4: User Story 4 — Segmented Full-Text Translation, Partial Retry & Permission-Scoped Cache (Priority: P2)

### Tests for User Story 4
- [ ] T011 [P] [US4] Segmented translation, locator parity, partial-failure retry, quota, and Zone A/C isolation tests (confirming 1:1 `blk_v1_*` / `trn_v1_*` alignment, code/formula passthrough, `retry_failed_only` preserving completed segments, and 0 cross-user Zone C cache reads) in `backend/apps/translation/tests/test_article_translation.py`

### Implementation for User Story 4
- [ ] T012 [US4] Implement token-budget block/transcript segmenter (`priority_locator_id` ordering, `code`/`formula` passthrough) and 1:1 `locator_id` output validator + terminology glossary extractor in `backend/apps/translation/segmenter.py` and `backend/apps/translation/validator.py`
- [ ] T013 [US4] Implement `POST/GET /v1/translations/articles/{article_id}`, `GET /v1/translations/jobs/{job_id}`, and `POST /v1/translations/jobs/{job_id}/cancel` with permission-scoped R2 caching, `retry_failed_only`, and `TranslationQuotaLedger` enforcement in `backend/apps/translation/service.py` and `backend/apps/translation/api.py`
- [ ] T014 [US4] Wire Cloudflare Queue/Workflow consumer for durable multi-segment completion and partial retry in `infra/workflows/article-translation.ts`

**Checkpoint**: Full-text segmented translation backend passes contract, locator-parity, partial-retry, and Zone C isolation tests.

---

## Phase 5: User Story 3 — Seamless Original / Full Translation / Bilingual Reader with Exact `locator_id` Position (Priority: P1) 🎯 MVP

### Tests for User Story 3
- [ ] T015 [P] [US3] Swift Testing suite for `TranslationAPIClient`, `GRDB.swift` offline translated-block caching, `locator_id` anchor preservation across mode switches, and partial-segment retry state in `ios/Packages/ReaderPodCore/Tests/TranslationStoreTests.swift`

### Implementation for User Story 3
- [ ] T016 [US3] Implement `TranslationAPIClient` and `TranslationStore` (progressive segment polling/merging, cancellation, `retry_failed_only`, and `GRDB.swift` offline persistence) in `ios/Packages/ReaderPodCore/Sources/Network/TranslationAPIClient.swift`
- [ ] T017 [US3] Implement `ReaderModeBar` (Original / Full Translation / Bilingual toggle, non-blocking progress bar, cancel button, MT disclosure) and `BilingualBlockListView` (1:1 `locator_id` `ScrollPosition` anchor preservation, preserved links/headings/quotes/code/images, inline per-segment retry, and per-paragraph `accessibilityLanguage` for VoiceOver) in `ios/Apps/ReaderPodApp/SharedUI/`

**Checkpoint**: Original, Full Translation, and Paragraph-by-Paragraph Bilingual reading work seamlessly online and offline with exact `locator_id` restoration on iPhone & iPad.

---

## Phase 6: Local Real Acceptance, Latency/Cost Baselines & Converge

- [ ] T018 Verify end-to-end `en` -> `zh-Hans` (and secondary BCP-47 pair) translation on real 3,000+ word English long-form articles across iPhone & iPad simulators/devices: verify zero-drift `locator_id` mode switching, Discover one-tap original reveal, partial-segment retry, Zone C isolation, and Airplane Mode offline bilingual reading
- [ ] T019 Record reproducible baselines (`SC-005`) for first-segment latency (p50/p95), full-article latency, cache hit rate, token consumption, and per-article USD cost via Cloudflare AI Gateway & PostHog
- [ ] T020 Verify accessibility (VoiceOver `accessibilityLanguage` voice switching, Dynamic Type, Dark/Light/Sepia/Pure-Black themes, Reduce Motion) and run `/speckit-converge` before opening feature PR
