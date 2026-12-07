# Implementation Plan: Global Content Discovery, Cold Start & Explainable Ranking

**Branch**: `002-discover-and-cold-start` | **Date**: 2026-12-07 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/002-discover-and-cold-start/spec.md`, Constitution v1.1.0, and accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0005`](../../docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md).

## Summary

Deliver ReaderPod's P0 **Discover** tab using the 2026-12-07 **Section-based Editorial Layout** (outer vertical scroll with per-section horizontal snapping carousels for `Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, and `Timeless Classics`) within the strict 4-entrypoint primary navigation (`Discover`, `Inbox`, `Queue`, `Search`). On the backend, build a zero-user cold-start ingestion pipeline (Django Admin curated RSS feeds, Hacker News API, and `EditorialPick` slots executed via Cloudflare Cron Triggers, Queues, and Workflows), privacy-respecting trending aggregation with honest external/editorial fallback, and explainable lightweight personalization powered by rule-based affinity + PlanetScale Postgres `pgvector` semantic recall, exposed via Django Ninja OpenAPI 3.1 endpoints authenticated with Clerk Bearer JWTs.

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 Liquid Glass / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workers / Queues / Workflows / Cron Triggers)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (`NavigationStack`, `ScrollView`, `LazyVStack`, `LazyHStack`, `.scrollTargetBehavior(.viewAligned)`, `.containerRelativeFrame(.horizontal, ...)`, native `TabView`, restrained Liquid Glass), `GRDB.swift` (offline Discover snapshot cache), **Clerk iOS SDK**, **PostHog iOS SDK**.
- **Backend (`backend/`)**: Python + **Django + Django Ninja** (Django Admin for `DiscoverySource` & `EditorialPick` curation; async Pydantic REST API), **Clerk JWKS JWT verification** (optional on cold-start feed, required on feedback/preferences/events), **PostHog Django Middleware**, `openai` Python SDK routed through **Cloudflare AI Gateway (`/compat`)** for optional text embeddings.
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (`pgvector` + `vectorscale` for semantic recall), **Cloudflare Containers + Workers**, **Cloudflare R2** (Zone A public cover artwork / article JSONs), **Cloudflare KV / Cache** (cold-start anonymous feed edge caching), **Cloudflare Cron Triggers + Queues + Workflows** (incremental RSS/HN polling, dead-link probes, trending rollup).
- **Deferred / Unverified Candidates**: Google Agent Search / Ranking API / Media Recommendations are NOT enabled at P0; revisit only via ADR if `pgvector` + rule-based ranking proves insufficient.

**Storage**: PlanetScale for Postgres (`discovery_*` Zone A catalog/signals + Zone B user preferences/feedback) + Cloudflare R2 (`public-catalog/` Zone A assets) + Cloudflare KV (short-TTL cold-start section cache) + local `GRDB.swift` SQLite snapshot cache on iOS/iPadOS.

**Testing**: `pytest` + `pytest-django` (Django Ninja contract tests, zero-user cold-start ingestion tests, Zone A isolation tests, bot-burst trending tests, `"Not Interested"` & reset tests); Swift Testing / `XCTest` + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS).

**Performance Goals**: Measure real baselines (`SC-005`) for `GET /v1/discover/feed` p50/p95 latency (cold-start KV hit vs. personalized `pgvector` query), catalog freshness (median age), domain diversity (<= 25% per carousel), and 60/120fps carousel scrolling on real iPhone & iPad devices before locking hard production SLAs.

**Constraints**: Strict 4-tab IA; zero fabricated ranks/reasons/scores; zero Zone B/C private leakage into Zone A; zero AWS services; no always-on polling daemons; graceful degradation when embedding provider or external APIs fail.

**Scale/Scope**: P0 MVP supporting 0 -> 10,000 active users with catalog size of 5,000–50,000 active Zone A public articles, bounded embedding cost via Cloudflare AI Gateway caching and on-ingest-only embedding for quality-passing Zone A items.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Matter-First, Discover IA & Native Apple** | PASS | Adopts 2026-12-07 Section-based Editorial Layout (outer vertical scroll + horizontal carousels for all 6 sections), visual restraint, strict 4-tab IA (`Discover`/`Inbox`/`Queue`/`Search`), and SwiftUI-first snapping APIs. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared Swift package (`ReaderPodCore`) + dedicated iPhone and iPad Discover presentation layers; no cross-platform frameworks or unplanned platform abstractions. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Discover cards reference canonical `article_id` and `detected_language`, ready for `003` translated titles/summaries and one-tap original reveal without altering locator semantics. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Strict Zone A public-only catalog (`visibility_zone = 'public'`, `access_state = 'public_full'`); Zone B user preferences/feedback isolated per `user_id`; zero paywalled/private leakage; SSRF guards reused from `001`. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | `GRDB.swift` offline Discover snapshot; dead-link + extraction completeness gating (`HTTP 200` != completeness); truthful reason labels with honest external/editorial fallback; Dynamic Type, VoiceOver, Dark/Light, Reduce Motion; baselines measured before SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Uses Django + Django Ninja + Django Admin, PlanetScale Postgres (`pgvector`), Cloudflare Containers/Workers/R2/KV/Queues/Workflows/Cron/AI Gateway, Clerk, PostHog, GRDB.swift; zero AWS; Google Ranking API kept strictly out of P0. |

## Project Structure

### Documentation (this feature)

```text
specs/002-discover-and-cold-start/
├── spec.md                       # Feature specification
├── plan.md                       # This file (aligned with Constitution v1.1.0 & ADRs 0001-0005)
├── data-model.md                 # PlanetScale Postgres (pgvector) + KV + GRDB.swift schema
├── contracts/
│   └── discover-api.yaml         # OpenAPI 3.1 REST contract (Django Ninja)
└── tasks.md                      # Phased user-story-sliced tasks
```

### Source Code (target repository layout)

```text
ios/
├── Packages/
│   └── ReaderPodCore/
│       └── Sources/
│           ├── Models/           # DiscoverFeed, DiscoverSection, DiscoverCard, RecommendationReason, DiscoverPreferences
│           ├── Network/          # DiscoverAPIClient (OpenAPI-aligned)
│           └── Storage/          # GRDB.swift local_discover_sections & local_discover_cards snapshot cache
└── Apps/
    └── ReaderPodApp/
        ├── iPhone/               # DiscoverTabView (outer vertical scroll + horizontal carousels), 4-tab integration
        ├── iPad/                 # Adaptive iPad Discover layout (wider cards, See All grid, sidebar integration)
        └── SharedUI/             # DiscoverCardView, DiscoverCarouselSectionView, ReasonBadgeView, NotInterestedMenu, DiscoverSettingsView

backend/
└── apps/
    ├── discovery/
    │   ├── models.py             # DiscoverySource, DiscoveryCatalogItem (pgvector), EditorialPick, ExternalTrendSignal, PlatformEngagementSignal, UserDiscoveryPreference, UserDiscoveryFeedback
    │   ├── admin.py              # Django Admin curation UI (sources, editorial picks, timeless classics, dead-link suppression)
    │   ├── ingestion.py          # Cold-start RSS + Hacker News API ingestion, dedup, quality & dead-link checks
    │   ├── embeddings.py         # Cloudflare AI Gateway (/compat) embedding client with graceful fallback
    │   ├── trending.py           # Privacy-respecting unique-user engagement rollup, time decay & bot filtering
    │   ├── ranking.py            # Section assembly, rule-based + pgvector recall, diversity/freshness rerank, honest reason labeling
    │   ├── api.py                # Django Ninja router (/v1/discover/*)
    │   └── tests/                # Contract, cold-start, Zone A isolation, trending, feedback & reset tests
    └── ingestion/                # Reuses 001 canonicalizer, SSRF guard, and Fetcher/Parser pipeline

infra/
└── workflows/
    ├── discover-ingestion.ts     # Cloudflare Cron Trigger + Queue + Workflow for RSS/HN polling & dead-link probes
    └── discover-trending.ts      # Scheduled Cloudflare Cron Trigger for trending aggregation & KV snapshot refresh
```

## Complexity Tracking

No Constitution violations requiring exception justification. Personalization intentionally uses PlanetScale Postgres `pgvector` + deterministic rule-based reranking (diversity, freshness, topic/author affinity) rather than introducing a bespoke ML training pipeline or unverified third-party ranking vendor at P0.
