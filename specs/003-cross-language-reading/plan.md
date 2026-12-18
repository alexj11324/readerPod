# Implementation Plan: Cross-Language Discovery, Full Translation & Bilingual Reading

**Branch**: `003-cross-language-reading` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/003-cross-language-reading/spec.md`, Constitution v1.1.0, and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver ReaderPod's language-agnostic cross-language reading system (`en` -> `zh-Hans` launch pair) across Discover and the native iPhone/iPad Reader. On the backend, build an on-demand segmented translation engine inside `backend/apps/translation/` using **Django Ninja** (OpenAPI 3.1), **PlanetScale for Postgres** (job/cache/quota metadata), **Cloudflare R2** (strictly permission-scoped Zone A vs. Zone C translated block JSON artifacts), and **Cloudflare AI Gateway (`/compat`) + `openai` Python SDK** behind a narrow `TranslationProvider` abstraction with timeout, retry, fallback, terminology glossary propagation, and cost/quota logging. On the Apple client, extend `ReaderPodCore` (`GRDB.swift` offline translation cache) and the native SwiftUI Reader/Discover views with one-tap original reveal, machine-translation disclosure, Original / Full Translation / Paragraph-by-Paragraph Bilingual switching, progressive segment display with partial retry, and exact `locator_id` scroll anchoring.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workflows / Queues for long-article background segment completion)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (`ScrollPosition` / `scrollPosition(id:)` bound to `locator_id`, native `Picker` / Liquid Glass toolbar controls, `accessibilityLanguage` per paragraph), `GRDB.swift` (SQLite offline cache for `local_translated_blocks` and `local_translation_state`), **Clerk iOS SDK**, **PostHog iOS SDK**.
- **Backend (`backend/`)**: Python + **Django + Django Ninja** (async Pydantic endpoints, OpenAPI 3.1), **Clerk JWKS JWT verification**, **PostHog Django Middleware**, **`openai` Python SDK** configured with **Cloudflare AI Gateway `/compat`** base URL (no LiteLLM, no Vercel AI Gateway).
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (`translation_*` tables), **Cloudflare Containers + Workers**, **Cloudflare R2** (Zone A `public-translations/` vs. Zone C `private/<user_id>/translations/`), **Cloudflare Queues + Workflows** (durable multi-segment execution & partial-retry orchestration), **Cloudflare AI Gateway** (unified logging, caching, rate-limiting, provider fallback across Gemini / OpenAI / Anthropic / Workers AI).

**Storage**: PlanetScale for Postgres (`ArticleTranslationCache`, `DiscoverCardTranslation`, `TranslationJob`, `TranslationQuotaLedger`) + Cloudflare R2 (immutable versioned `TranslatedBlock` JSON payloads) + local `GRDB.swift` SQLite cache on iOS/iPadOS.

**Testing**: `pytest` + `pytest-django` (OpenAPI contract tests, Zone A/C cache isolation tests, segment alignment & code-block passthrough tests, partial-failure retry tests, quota enforcement tests, mocked & real CF AI Gateway `/compat` integration tests); Swift Testing / `XCTest` + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS).

**Performance Goals**: Measure real baselines (`SC-005`) on real English long-form articles (3,000+ words) for first-segment latency (p50/p95), full-article completion latency, cache hit rate, token usage, and per-article USD cost before locking production SLAs.

**Constraints**: No unbounded pre-translation; zero summaries replacing full text; strict Zone A vs. Zone C cache isolation; exact `locator_id` 1:1 parity; full offline usability once cached; zero AWS services; zero copyleft code copying.

**Scale/Scope**: P0 MVP supporting 100 -> 10,000 active users with strict per-user daily/monthly translation token quotas and Cloudflare AI Gateway cost visibility.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Language-agnostic BCP-47 architecture (`en` -> `zh-Hans` launch pair); translation controls live strictly inside content detail & Discover card reveal (no extra primary tabs); native SwiftUI reader modes. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared `ReaderPodCore` translation store/cache + adaptive iPhone/iPad bilingual presentation (including iPad comfortable line-width column); zero cross-platform frameworks. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Every `TranslatedBlock` maps 1:1 to canonical `blk_v1_*` or `trn_v1_*` `locator_id`; exact reading position preserved across mode switches; rich structure preserved; MT disclosure & one-tap original reveal mandatory. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | On-demand only (no unbounded web pre-translation); Zone C private/paywalled translations strictly scoped under `private/<user_id>/translations/...`; zero cross-user cache reads. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Local `GRDB.swift` cache enables offline Original/Full/Bilingual reading; output validation gates malformed translations; per-paragraph `accessibilityLanguage` for VoiceOver; latency & cost baselines measured before SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Uses Django Ninja, PlanetScale Postgres, Cloudflare R2/Queues/Workflows/AI Gateway (`/compat`) + `openai` Python SDK (ADR 0004), Clerk, PostHog, GRDB.swift; zero AWS; no LiteLLM; clean-room implementation (no unlicensed Read Frog code copying). |

## Project Structure

### Documentation (this feature)

```text
specs/003-cross-language-reading/
├── spec.md                       # Feature specification
├── plan.md                       # This file (aligned with Constitution v1.1.0 & ADRs 0001-0005)
├── data-model.md                 # PlanetScale Postgres + R2 + GRDB.swift translation schema
├── contracts/
│   └── translation-api.yaml      # OpenAPI 3.1 REST contract (Django Ninja + CF AI Gateway)
└── tasks.md                      # Phased user-story-sliced tasks
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           ├── Models/           # LanguagePreferences, ReaderDisplayMode, TranslatedBlock, TranslationJob, DiscoverCardTranslation
│           ├── Network/          # TranslationAPIClient (OpenAPI-aligned)
│           └── Storage/          # GRDB.swift local_translated_blocks & local_translation_state
└── Apps/
    └── ReaderPodApp/
        └── SharedUI/
            ├── ReaderModeBar.swift           # Original / Full Translation / Bilingual toggle + progress + cancel
            ├── BilingualBlockListView.swift  # 1:1 locator_id anchored SwiftUI renderer + inline partial retry
            ├── DiscoverCardTranslationView.swift # MT disclosure badge + one-tap original reveal
            └── LanguageSettingsView.swift    # BCP-47 preferred read/audio language & default mode settings

backend/
└── apps/
    ├── accounts/                 # Extends User with preferred_read_lang, preferred_audio_lang, default_reader_mode, translate_discover_cards
    └── translation/
        ├── models.py             # ArticleTranslationCache, DiscoverCardTranslation, TranslationJob, TranslationQuotaLedger
        ├── provider.py           # Narrow TranslationProvider interface + CF AI Gateway (/compat) openai SDK adapter
        ├── segmenter.py          # Token-budget block/transcript segmenter, priority ordering, code/formula passthrough
        ├── validator.py          # 1:1 locator_id parity, non-empty output, and glossary consistency validator
        ├── storage.py            # Permission-scoped Zone A vs. Zone C R2 artifact reader/writer
        ├── service.py            # On-demand orchestration, progressive persistence, partial retry, quota enforcement
        ├── api.py                # Django Ninja router (/v1/users/me/language-preferences, /v1/translations/*)
        └── tests/                # Contract, Zone A/C isolation, locator parity, partial failure & quota tests

infra/
└── workflows/
    └── article-translation.ts    # Cloudflare Queue/Workflow consumer for multi-segment background completion & retry
```

## Complexity Tracking

No Constitution violations requiring exception justification. Routing through Cloudflare AI Gateway `/compat` with the standard `openai` Python SDK eliminates proxy middleware (LiteLLM) while preserving multi-provider fallback, caching, and cost observability.
