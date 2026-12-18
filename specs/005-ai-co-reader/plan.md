# Implementation Plan: Grounded AI Co-Reader & Verifiable Citations

**Branch**: `005-ai-co-reader` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/005-ai-co-reader/spec.md`, Constitution v1.1.0, and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver ReaderPod's grounded AI Co-Reader inside the native iOS & iPadOS reader (sheet on iPhone, dedicated side panel on iPad) supporting selected-text & whole-article Q&A, terminology explanations, background context, and clean user-initiated inline summaries. All LLM invocations route through **Cloudflare AI Gateway (`/compat/chat/completions`)** behind narrow runtime-appropriate provider interfaces (`ADR 0004` / `ADR-0107` — no LiteLLM, no Vercel AI Gateway). Django services use the official **`openai` Python SDK**; migrated Edge TypeScript paths use **Vercel AI SDK** with `@ai-sdk/openai-compatible` purely as a client/runtime library. Migrated generation uses schema-validated structured output rather than handwritten upstream SSE parsing or regex extraction. Issue `#107` Phases 1–4 extend that boundary to clean Summary bullets, Folio Q&A UI Message Stream v1, block translation arrays (`Output.array` / `elementStream`), entity resolution (`Output.object`), and final client/server cleanup of legacy regex/state-machine extraction while deleting private separators and application-level translation region hedging from migrated paths. Every in-article citation passes through an authoritative server-side **Citation Grounding Gate** (plus a defensive client-side guard) bound strictly to canonical `locator_id` blocks so hallucinated citations are stripped/flagged before render, while external context/retrieval is visually and semantically separated from in-article evidence and offline mode degrades gracefully.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 Liquid Glass / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1, SSE streaming); TypeScript (Cloudflare Workers edge gateway)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (iPhone sheet/drawer + iPad side panel inside content detail), **`GRDB.swift`** (offline read-through cache of Co-Reader threads/messages), **Clerk iOS SDK**, **RevenueCat** (entitlement tier), **PostHog iOS SDK** (TTFT, citation-jump, error telemetry).
- **Backend (`backend/apps/ai_companion/`)**: Python + **Django + Django Ninja**, official **`openai` Python SDK** pointed at **Cloudflare AI Gateway `/compat`** base URL inside `LLMProvider` abstraction, **Clerk JWKS JWT verification**, **PostHog Django Middleware**.
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (`pgvector` available for intra-article block retrieval on very long articles/transcripts), **Cloudflare Containers + Workers**, **Cloudflare AI Gateway** (unified logging, rate-limiting, cost visibility, request retries, and verified multi-provider fallback across Gemini / OpenAI / Anthropic / Workers AI), **Cloudflare R2** (read-only access to canonical `ContentBlock` / `TranscriptDocument` JSONs), **Vercel AI SDK 7 + `@ai-sdk/openai-compatible` + Zod** for migrated Edge structured-output paths.
- **Unverified Candidates (Isolated Behind Interfaces)**:
  - Specific default LLM model IDs routed via CF AI Gateway `/compat` (benchmarked on citation precision, `en`/`zh-Hans` quality, TTFT, and token cost).
  - Optional external search/retrieval provider (e.g., Exa / Parallel / web search API behind narrow `ExternalRetrievalProvider` interface — strictly optional and gated by user toggle + privacy sanitizer).

**Storage**: PlanetScale for Postgres (`CoReaderThread`, `CoReaderMessage`, `CoReaderUsageLedger` — Zone B) + local `GRDB.swift` cache (`local_co_reader_threads`, `local_co_reader_messages`) for offline read-only history.

**Testing**: `pytest` + `pytest-django` (Django Ninja contract tests, Citation Grounding Gate unit & adversarial hallucination tests, Zone B/C tenant isolation tests, prompt-injection defense tests, quota `429` tests, mocked `LLMProvider` streaming & cancellation tests); Swift Testing / `XCTest` (client defensive citation validator, offline degradation state machine, citation-jump coordinator) + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS).

**Performance Goals**: Progressive SSE streaming to minimize perceived latency; measure real baselines (`SC-005`) for TTFT (p50/p95), full completion latency, stripped-citation rate, and per-query USD cost on real English long-form articles before locking production SLAs.

**Constraints**: 100% rendered in-article citation validity (zero fabricated citations); strict visual/VoiceOver separation of in-article vs. external context; zero Zone C private text leakage; graceful offline degradation; zero AWS; no LiteLLM / no Vercel AI Gateway.

**Scale/Scope**: P0 MVP supporting 100 -> 10,000 active users with RevenueCat-backed per-user token/message quotas and Cloudflare AI Gateway rate limiting.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Co-Reader lives strictly inside content detail (iPhone sheet, iPad side panel); 4 primary tabs preserved; never replaces full-text reading/translation with summaries; SwiftUI-first + Liquid Glass. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Shared `ReaderPodCore` Co-Reader client, defensive citation validator, and `GRDB.swift` thread cache; dedicated iPhone sheet and iPad side-panel UX. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Citations strictly bound to `blk_v1_*` / `trn_v1_*` `locator_id`; hallucinated citations stripped/flagged before render; in-article evidence clearly distinguished from external retrieval; language-agnostic prompting. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Zone B thread scoping by `user_id`; Zone C private article text never leaked to shared gateway caches, Zone A, or external search queries; RevenueCat quota enforcement with zero data loss on offline/downgrade. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Graceful offline degradation keeping reading/notes/history usable; Dynamic Type, VoiceOver, Reduce Motion, 4 themes; real TTFT/cost/citation-accuracy baselines measured before SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Cloudflare AI Gateway `/compat` remains the network boundary (`ADR 0004` / `ADR-0107`); Django uses the `openai` Python SDK and migrated Edge Workers use Vercel AI SDK as a client library only; Django Ninja, PlanetScale Postgres, GRDB.swift, Clerk, RevenueCat, PostHog; zero AWS, zero LiteLLM, zero Vercel AI Gateway. |

## Project Structure

### Documentation (this feature)

```text
specs/005-ai-co-reader/
├── spec.md                       # Feature specification
├── plan.md                       # This file
├── data-model.md                 # PlanetScale Postgres + GRDB schema
├── contracts/
│   └── co-reader-api.yaml        # OpenAPI 3.1 REST + SSE contract (Django Ninja)
└── tasks.md                      # Phased user-story-sliced tasks
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           └── CoReader/         # CoReaderModels, CoReaderAPIClient (SSE), DefensiveCitationValidator, CoReaderThreadStore (GRDB)
└── Apps/
    └── ReaderPodApp/
        ├── SharedUI/
        │   └── CoReader/         # CoReaderView, CitationChipView, EvidenceBadgeView, CoReaderComposerView, OfflineCoReaderBanner
        ├── iPhone/               # In-reader Co-Reader modal sheet with tap-citation-to-collapse-and-jump
        └── iPad/                 # Dedicated resizable AI Co-Reader side panel with live side-by-side citation jump

backend/
└── apps/
    └── ai_companion/
        ├── models.py             # CoReaderThread, CoReaderMessage, CoReaderUsageLedger
        ├── providers/
        │   ├── base.py           # Narrow LLMProvider & optional ExternalRetrievalProvider protocols
        │   ├── cf_gateway.py     # Cloudflare AI Gateway (/compat) adapter using official openai Python SDK
        │   └── mock.py           # Deterministic test provider (including hallucination-injection fixtures)
        ├── grounding.py          # Authoritative Citation Grounding Gate (locator_id validation, quote check, strip/flag)
        ├── retrieval.py          # Intra-article block retriever for long articles + prompt-injection delimiter builder
        ├── service.py            # Thread orchestration, quota guard, streaming SSE & cancellation, usage ledger
        └── api.py                # Django Ninja endpoints matching co-reader-api.yaml

infra/
└── workers/
    └── ai/
        ├── provider.ts           # Shared Cloudflare AI Gateway /compat provider factory with Gate D admission
        ├── schemas.ts            # Zod structured-output schemas for migrated Folio paths
        ├── summary.ts            # AI SDK generateText/streamText Summary implementation + legacy SSE adapter
        ├── folio-chat.ts         # AI SDK structured Q&A + UI Message Stream v1 / legacy SSE adapters
        ├── translation.ts        # AI SDK Output.array/elementStream block translation helpers
        └── entity.ts             # AI SDK Output.object entity-resolution helper
```

```text
ios/Packages/ReaderPodCore/Sources/ReaderPodCore/
└── VercelUIMessageStreamDecoder.swift  # Pure Swift UI Message Stream v1 SSE decoder
```

## Complexity Tracking

No Constitution violations requiring exception justification. LLM model selection and optional external retrieval vendor remain isolated behind `LLMProvider` / Edge provider factories and `ExternalRetrievalProvider` so citation grounding, UI, and contracts remain vendor-independent. Vercel AI SDK is used only as a TypeScript client/runtime library; it does not introduce Vercel AI Gateway or any non-Cloudflare network dependency. Cloudflare dynamic-route fallback remains disabled until region/provider behavior, Gate D SKU pricing, structured-output compatibility, and quality are verified (`ADR-0107`).
