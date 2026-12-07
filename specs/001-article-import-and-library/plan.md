# Implementation Plan: Article Import & Unified Reading Library

**Branch**: `001-article-import-and-library` | **Date**: 2026-12-06 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/001-article-import-and-library/spec.md`

## Summary

Deliver ReaderPod's foundational P0 loop for web article ingestion, structured block extraction with stable `locator_id` identifiers, unified `Inbox` / `Queue` / `Archive` library management, compliant RSS/author subscriptions, offline reading cache, and strict three-zone privacy isolation across a single shared native iOS/iPadOS Swift project and a Cloudflare-first Python/Django + PostgreSQL backend.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 18+ / iPadOS 18+); Python 3.12+ / Django 5.x (backend); TypeScript (Cloudflare Workers edge gateway & extraction spike)

**Primary Dependencies**:
- *Decided*: SwiftUI (selective UIKit `SFSafariViewController` / Share Extension), Django + Django REST Framework, PostgreSQL, Cloudflare Workers / Containers / R2 / Queues / Workflows / Cron Triggers
- *Candidates (Pending Spike/ADR)*: Mozilla Readability vs. Defuddle (`research.md` §1); local-only Realm Swift vs. SwiftData vs. GRDB/SQLite (`research.md` §2); non-AWS managed PostgreSQL vendor (`ADR 0001`)

**Storage**: PostgreSQL (metadata, library state, feeds, search index) + Cloudflare R2 (Zone A public catalog vs. Zone C private extracted blocks/images) + local iOS/iPadOS App Group database & file cache

**Testing**: `pytest` + `pytest-django` (backend unit/contract/isolation tests); `XCTest` / Swift Testing + XCUITest on real iOS & iPadOS simulators/devices

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS). macOS, Android, Windows, Linux, and standalone Web reader are out of scope.

**Project Type**: Native Apple mobile/tablet app (`ios/`) + Cloudflare-hosted Django REST API & async pipelines (`backend/`, `infra/`)

**Performance Goals**: Measure real baselines first (`SC-005`) on 20 real English long-form articles (extraction latency, local cold-open time, offline search latency, R2 footprint) before locking hard production SLAs.

**Constraints**: Full offline readability for saved articles; zero paywall bypassing; strict Zone A/B/C isolation; SSRF & HTML sanitization; zero AWS services; no always-on polling bots.

**Scale/Scope**: P0 MVP supporting single-user to early-cohort scale (100 -> 10,000 active users) with on-demand Cloudflare scaling and documented post-credit cost model.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Matter-First & Native Apple** | PASS | Article-first Inbox/Queue/Archive flow; SwiftUI native iPhone & iPad layouts; `SFSafariViewController` fallback; zero EPUB blockers. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared Swift project (`ReaderPodCore` + iPhone/iPad UI adapters); no Flutter/RN/KMP; no macOS/Android/Web abstractions. |
| **III. Stable Content Locator** | PASS | Deterministic `blk_v1_<index>_<hash8>` generated at extraction time (`data-model.md`) and shared with downstream translation/TTS/AI specs. |
| **IV. Privacy, Copyright & Tenant Isolation** | PASS | Paywall bypass explicitly prohibited; 401/403 falls back to `SFSafariViewController`; Zone A/B/C R2 & DB separation enforced (`FR-010`). |
| **V. Offline, A11y, Cost & Honest Metrics** | PASS | Offline local cache + offline Share Extension queue (`FR-008`, `FR-012`); baselines measured before thresholds (`SC-005`); no fabricated metrics. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Django + PG in CF Containers + Workers + R2 + Queues/Workflows/Cron; zero AWS; unverified candidates explicitly isolated in `research.md` & `ADR 0001`. |

## Project Structure

### Documentation (this feature)

```text
specs/001-article-import-and-library/
├── spec.md                       # Feature specification + Clarifications
├── plan.md                       # This file
├── research.md                   # Phase 0 candidate evaluation & spikes
├── data-model.md                 # Phase 1 entities, locator schema & state machine
├── contracts/
│   └── article-import-api.yaml   # Phase 1 OpenAPI 3.1 REST contract
├── checklists/
│   └── requirements.md           # Requirements-quality checklist
├── tasks.md                      # Phase 2 user-story-sliced implementation tasks
├── analysis-report.md            # Cross-artifact consistency & traceability report
└── verification-plan.md          # Local iOS/iPadOS + Cloudflare verification plan
```

### Source Code (target repository layout when implementation begins)

```text
ios/
├── Packages/
│   └── ReaderPodCore/            # Shared iOS + iPadOS domain, locator, API, offline cache
└── Apps/
    ├── ReaderPodApp/
    │   ├── iPhone/               # Native tab navigation, Spotlight search
    │   ├── iPad/                 # NavigationSplitView, sidebar, keyboard shortcuts
    │   └── SharedUI/             # Library list, article reader shell, fallback Safari view
    └── ShareExtension/           # Native iOS/iPadOS Share Extension + offline queue

backend/
├── readerpod/                    # Django project settings, URLs, middleware
└── apps/
    ├── extraction/               # URL canonicalization, SSRF guard, parser adapter, locator builder
    ├── library/                  # Inbox/Queue/Archive models, tags, search, REST API
    └── ingestion/                # RSS/Atom feed registry, incremental fetch, backoff, dedup

infra/
├── workers/                      # Cloudflare Workers edge gateway
├── containers/                   # Cloudflare Containers Dockerfile for Django + PostgreSQL
└── workflows/                    # Cloudflare Queues, Workflows & Cron Trigger definitions
```

**Structure Decision**: Two-tier native Apple client (`ios/`) + Cloudflare-hosted Django backend (`backend/`, `infra/`) matching Constitution Principle II and `docs/architecture/governance.md`. No source code is created during Issue #2 (governance & SDD walkthrough only).

## Complexity Tracking

No Constitution violations requiring exception justification. All unverified candidates are deferred to Phase 0 spikes and ADRs prior to production lock-in.
