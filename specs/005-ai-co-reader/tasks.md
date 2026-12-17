---
description: "Actionable, user-story-sliced implementation tasks for 005-ai-co-reader (aligned with ADRs 0001-0005)"
---

# Tasks: Grounded AI Co-Reader & Verifiable Citations

**Input**: Design documents from `/specs/005-ai-co-reader/` and accepted ADRs `0001`–`0005`
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/co-reader-api.yaml`

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Selected-Text & Article Q&A, `US2` Verifiable `locator_id` Citations, `US3` In-Article vs. External Evidence Separation, `US4` Offline Degradation, Quotas & Telemetry)

---

## Phase 1: Foundational Backend & Client Data Layer

**Purpose**: PlanetScale Postgres models, Cloudflare AI Gateway (`/compat`) `LLMProvider` using official `openai` Python SDK (`ADR 0004`), Citation Grounding Gate core, and `GRDB.swift` local thread cache.

- [ ] T001 Implement Django models & migrations for `CoReaderThread`, `CoReaderMessage`, and `CoReaderUsageLedger` in `backend/apps/ai_companion/models.py`
- [ ] T002 [P] Implement narrow `LLMProvider` protocol and `CloudflareAIGatewayProvider` using the official `openai` Python SDK pointed at Cloudflare AI Gateway `/compat/chat/completions` (timeouts, bounded retries, streaming, cancellation, token/cost telemetry; zero LiteLLM) in `backend/apps/ai_companion/providers/`
- [ ] T003 [P] Implement `DeterministicMockLLMProvider` (including valid citation fixtures and adversarial hallucinated-`locator_id` fixtures) in `backend/apps/ai_companion/providers/mock.py`
- [ ] T004 [P] Add `GRDB.swift` SQLite WAL migrations for `local_co_reader_threads` and `local_co_reader_messages` in `ios/Packages/ReaderPodCore/Sources/Storage/`

**Checkpoint**: Models, Cloudflare AI Gateway `/compat` adapter, mock fixtures, and local `GRDB.swift` cache tables ready.

---

## Phase 2: User Story 2 — Verifiable Inline Citations Bound Strictly to `locator_id` (Priority: P1)

*Note: Grounding Gate is built before streaming UI so 100% of responses are structurally verified from day one.*

### Tests for User Story 2
- [ ] T005 [P] [US2] Unit & adversarial tests for the server-side Citation Grounding Gate (valid `blk_v1_*`/`trn_v1_*` pass, hallucinated/malformed/cross-article/stale-version `locator_id` stripped and flagged, mismatched quote detected, prompt-injection delimiter verified) in `backend/apps/ai_companion/tests/test_grounding_gate.py`
- [ ] T006 [P] [US2] Swift Testing suite for `DefensiveCitationValidator` (strips any unresolvable `locator_id` against local `ContentBlock` / `TranscriptSegment` list before SwiftUI render) in `ios/Packages/ReaderPodCore/Tests/DefensiveCitationValidatorTests.swift`

### Implementation for User Story 2
- [ ] T007 [US2] Implement authoritative server-side Citation Grounding Gate (`validate_and_strip_citations`) and intra-article block retriever + prompt-injection delimiter builder in `backend/apps/ai_companion/grounding.py` and `backend/apps/ai_companion/retrieval.py`
- [ ] T008 [P] [US2] Implement client-side `DefensiveCitationValidator` in `ios/Packages/ReaderPodCore/Sources/CoReader/DefensiveCitationValidator.swift`

**Checkpoint**: Both server and client strictly enforce 0 rendered hallucinated citations.

---

## Phase 3: User Story 1 & User Story 3 — In-Reader Q&A, Term Explanations, Background Context & Evidence Separation (Priority: P1)

### Tests for User Stories 1 & 3
- [ ] T009 [P] [US1] Contract & tenant-isolation tests for `GET/POST /v1/co-reader/threads`, `GET/DELETE /v1/co-reader/threads/{id}`, `POST /v1/co-reader/threads/{id}/messages` (JSON + SSE streaming), and `POST /v1/co-reader/messages/{id}/cancel` in `backend/apps/ai_companion/tests/test_co_reader_contract.py`
- [ ] T010 [P] [US3] Evidence-separation tests verifying `answer_sections` strictly label `in_article` vs. `external_retrieval` vs. `general_context`, "Article Only" mode declines out-of-scope questions with 0 fabricated citations, and Zone C private text never leaks to external retrieval queries or shared caches in `backend/apps/ai_companion/tests/test_evidence_separation.py`

### Implementation for User Stories 1 & 3
- [ ] T011 [US1] Implement `CoReaderService` (thread lifecycle, selected-text & whole-article prompt construction for `qa|explain_term|background|followup`, optional `ExternalRetrievalProvider` privacy-sanitized hook, Grounding Gate integration, SSE streaming, cancellation) in `backend/apps/ai_companion/service.py`
- [ ] T012 [US1] Implement Django Ninja endpoints matching `contracts/co-reader-api.yaml` in `backend/apps/ai_companion/api.py`
- [ ] T013 [P] [US1] Implement `CoReaderAPIClient` (SSE streaming + cancellation) and `CoReaderThreadStore` (`GRDB.swift` read-through cache) in `ios/Packages/ReaderPodCore/Sources/CoReader/`
- [ ] T014 [US3] Implement SwiftUI `CoReaderView`, `CitationChipView` (tap-to-jump + highlight `locator_id` in `004` reader), `EvidenceBadgeView` (distinct visual + VoiceOver badges for "From Article" vs. "External Context" vs. "External Source"), and "Article Only" toggle in `ios/Apps/ReaderPodApp/SharedUI/CoReader/`
- [ ] T015 [US1] Wire selected-text reader actions ("Ask Co-Reader", "Explain Term", "Background Context") into `004`'s `SelectionActionMenu`, iPhone in-reader sheet (collapse-and-jump on citation tap), and iPad dedicated AI Co-Reader side panel (side-by-side live jump + keyboard shortcut) in `ios/Apps/ReaderPodApp/iPhone/` and `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Selected-text & article Q&A, verifiable citation jumps, and unmistakable in-article vs. external evidence separation work end-to-end on iPhone & iPad.

---

## Phase 4: User Story 4 — Graceful Offline Degradation, Quotas & Cost Telemetry (Priority: P2)

### Tests for User Story 4
- [ ] T016 [P] [US4] Quota enforcement (`429 quota_exceeded` before LLM call), `CoReaderUsageLedger` telemetry logging, and gateway timeout (`504`) tests in `backend/apps/ai_companion/tests/test_quota_and_telemetry.py`
- [ ] T017 [P] [US4] Swift Testing suite for offline Co-Reader degradation (cached threads remain readable, composer disables cleanly, reader & annotations remain 100% usable) in `ios/Packages/ReaderPodCore/Tests/CoReaderOfflineTests.swift`

### Implementation for User Story 4
- [ ] T018 [US4] Implement RevenueCat-backed quota guard, `GET /v1/co-reader/quota`, and `CoReaderUsageLedger` recording (TTFT, latency, token counts, stripped citations, estimated USD cost) in `backend/apps/ai_companion/service.py` and `backend/apps/ai_companion/api.py`
- [ ] T019 [P] [US4] Implement `OfflineCoReaderBanner`, quota notice UI, and draft-preserving retry UX on timeout/error in `ios/Apps/ReaderPodApp/SharedUI/CoReader/`

**Checkpoint**: Offline degradation, quota enforcement, and Cloudflare AI Gateway + usage ledger telemetry verified.

---

## Phase 5: Local Real Acceptance, Baselines & Converge

- [ ] T020 Execute real iPhone & iPad simulator/device verification on real English long-form articles (`en` & `zh-Hans` queries): verify selected-text Q&A, term explanations, background context, 100% valid citation jumps, in-article vs. external visual/VoiceOver separation, Airplane Mode offline degradation, and Light/Dark/Sepia/Pure-Black + Dynamic Type compliance with screenshots/recordings
- [ ] T021 Record real Cloudflare AI Gateway baselines (TTFT p50/p95, completion latency, token usage, stripped-citation rate, estimated USD cost per query) before locking production SLAs
- [ ] T022 Run `/speckit-analyze` and `/speckit-converge` to confirm zero spec-to-implementation drift before opening feature PR

---

## Phase 6: Issue `#107` Vercel AI SDK / Cloudflare AI Gateway Migration (Binding Amendment)

**Purpose**: Replace brittle handwritten upstream parsing and regex extraction with Vercel AI SDK structured output while preserving Cloudflare AI Gateway, Gate D cost governance, and current iOS compatibility.

- [x] T023 [P] Create `docs/adr/ADR-0107-vercel-ai-sdk-cloudflare-ai-gateway-migration.md` documenting the `/compat` choice, AI SDK structured-output boundary, cache-version migration, Gateway-native retry boundary, and the documented lack of exact Vertex `global -> us` region control in dynamic routes
- [x] T024 [P] Implement shared Edge provider factory with `@ai-sdk/openai-compatible`, Cloudflare AI Gateway authentication, `cf-aig-*` retry/cache metadata, and Gate D fail-closed admission in `infra/workers/ai/provider.ts`
- [x] T025 Implement Zod summary schema and AI SDK `generateText` / `streamText` + `Output.object` Summary generation in `infra/workers/ai/schemas.ts` and `infra/workers/ai/summary.ts`
- [x] T026 Migrate Summary R2 cache keys to `cache/summaries/v2/`, prompt version to `2026-12-10.ai-sdk-v1`, and iOS disk cache to `folio_summaries_v3.json`
- [x] T027 Update Worker regression tests to assert `/compat/chat/completions`, OpenAI `response_format: json_schema`, Gateway-native retry headers, zero app-level Summary `global/us` hedge, clean streamed bullets, cache behavior, and kill-switch fail-closed behavior
- [x] T028 Verify live Cloudflare AI Gateway + Vertex structured-output behavior with production-safe credentials before enabling any cross-provider dynamic-route fallback (no production mutation from this task)
- [x] T029 Migrate Folio Q&A to AI SDK UI Message Stream protocol in a follow-up phase, including standard `text-delta`, `source-url`, `data-citations`, and `data-follow-ups` parts plus explicit iOS protocol negotiation
- [x] T030 Migrate translation arrays and entity resolution to `Output.array` / structured objects in follow-up phases, then delete legacy regex/state-machine extraction paths only after replacement paths are fully verified
- [ ] T031 After CI-only production deployment, live-verify structured translation and entity resolution through Cloudflare AI Gateway + Vertex, including cache replay, complete-block streaming, Markdown/CJK integrity, metadata actions, and deterministic entity fallback behavior
- [x] T032 Delete the remaining iOS legacy locator-stripping regex (`stripLeakedLocatorIDs`) after structured-output replacement paths are verified, while preserving pure CJK/CommonMark emphasis normalization and regression tests
