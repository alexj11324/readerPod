---
description: "Actionable, user-story-sliced implementation tasks for 002-discover-and-cold-start (aligned with Constitution v1.1.0 & ADRs 0001-0005)"
---

# Tasks: Global Content Discovery, Cold Start & Explainable Ranking (Discover V2 — 2026-12-09)

**Input**: Design documents from `/specs/002-discover-and-cold-start/` and accepted ADRs `0001`–`0006`, `ADR-0011`, `ADR-0014`, `ADR-1037`

**FR-019 refresh.** R1: narrow only the authenticated hybrid forwarding path. R2: bound and reuse personalized candidate work without loading bodies. R3: remove duplicate author index writes from batch reads. R4: exercise parity, query shape, isolation, fallback and offline timing per verification plan.

**#405 publication retirement.** Verify raw-only input returns unavailable and the cron tick only captures/enqueues, then verify ordinary release publishes validated output through the existing writer, including previously eligible historical works. Keep unrelated ranking and account behavior intact.

> **2026-12-09 Discover V2 Task Alignment**: Superseded tasks (`T006` embedding generator, `pgvector` HNSW dependency, Google Ranking API, Discover background AI pre-warming) are replaced by Phase V2 tasks below.

## Phase V2: 2026-12-09 Discover V2 Implementation (Issues `#1`, `#5`, `#7`, `#8`, `#9`, `#11`, `#14`)

- [x] V2-001 Install official TypeSafe Agent Skill (`.agents/skills/typesafe-ai/SKILL.md`) and `typesafe-sdk==0.7.6`
- [x] V2-002 Update conflicting ADRs (`ADR-0011`, `ADR-0014`, `docs/adr/README.md`) and Specs (`002`, `003`, `005`) to 2026-12-09 Discover V2 contract
- [ ] V2-003 Disable Discover background AI pre-warming across `infra/workers/discover-prewarm.ts`, `infra/workers/index.ts`, and `infra/wrangler.jsonc` (once-per-24h Discover Cron, safe legacy queue drain, `POST /v1/ops/discover/prewarm` -> 410, paid search disabled by default)
- [ ] V2-004 Implement server-side free FxTwitter X Article/Post extraction + free-first extraction waterfall (`dom_readability` → `firecrawl_local` → `cf_browser_run`, paid cloud disabled by default) in `infra/workers/extract.ts` and `backend/apps/extraction/service.py`
- [ ] V2-005 Upgrade `infra/workers/discover.ts` to 24h TTL, full qualified catalog retention, expanded free-first sources (Kagi Small Web, HN, Lobsters, Techmeme, Longreads, AL Daily, Apple Podcasts Top Episodes; XWorkMind enabled with zero license metadata/gates), honest `published_at`/`summary`, and remove Google Ranking API dependency (`infra/workers/jev.ts` optional Jev adapter)
- [ ] V2-006 Add incremental Django migration `0004_discover_v2_jev_and_supply` (`DiscoverySource` licensing/24h fields, `CatalogItem` nullable `published_at`/`quality_score`/podcast/rights/triage fields, `CuratorProfile`, `ArticleDiscoveryEvidence`, `ArticleDecision`, `ArticlePairRelation`, `DiscoverRecommendationSnapshot`, `DiscoverDailyRunLedger`, `ProviderCallLedger`)
- [ ] V2-007 Implement TypeSafe Jev System One engine (`backend/apps/discovery/jev/client.py`, `questions.py`, `scoring.py`) with `$5/mo` hard budget cap, 429 `Retry-After` backoff, privacy guard, truth-table triage, composite scoring, semantic dedup, and selective rerank
- [ ] V2-008 Implement free-first daily supply pipeline (`backend/apps/discovery/supply.py`), bounded SQL recall (`backend/apps/discovery/service.py`), snapshot caching, and offline eval + 7-day zero-background-AI verification gate (`backend/apps/discovery/evals.py`, `scripts/discover-v2-gate.sh`)
- [ ] V2-009 Verify iOS client DTO compatibility (`published_at: null`, empty `summary`, `content_kind`, zero background AI on save/open/refresh/sync) and run all architecture/contract/test gates
- [ ] V2-010 Implement managed PlanetScale TIN BM25 long-term catalog recall (`backend/apps/discovery/migrations/0009_catalog_tin_bm25.py`, `backend/apps/discovery/service.py`) merged with SQL channels for `For You` / `Because You Read`, including deterministic fallback tests, hybrid Edge/PostgreSQL serving continuity, durable canonical URL signal replication, stable client card identity, and post-deploy live TIN verification
- [x] V2-011 Upsert approved author/media bibliography metadata into the authoritative PostgreSQL catalog with canonical-URL dedupe, merged multi-author attribution, provenance evidence, bounded independent author-backfill source channel excluded from the 420–700 recommendation budget, and an idempotent migration for existing `AuthorArticle` rows
**Prerequisites**: `spec.md`, `plan.md`, `data-model.md`, `contracts/discover-api.yaml`, and `001-article-import-and-library` canonical article & `Queue` contracts

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no blocking dependencies)
- **[Story]**: Maps task to a user story (`US1` Section-Based Editorial Discover UI, `US2` Zero-User Cold-Start Ingestion, `US3` Honest Trending & Reason Labels, `US4` Explainable Personalization, Not Interested & Reset)

---

## Phase 1: Foundational Schema, Django Admin & Core Models (Blocking Prerequisites)

**Purpose**: Establish PlanetScale Postgres (`pgvector`) models for Zone A discovery catalog and Zone B user personalization/feedback, Django Admin curation, and `GRDB.swift` offline Discover snapshot tables.

- [ ] T001 Implement Django models and migrations (`DiscoverySource`, `DiscoveryCatalogItem` with `pgvector` `vector(1536)` + HNSW/vectorscale index, `EditorialPick`, `ExternalTrendSignal`, `PlatformEngagementSignal`, `EngagementEventDedup`, `UserDiscoveryPreference`, `UserDiscoveryFeedback`) in `backend/apps/discovery/models.py`
- [ ] T002 [P] Configure Django Admin curation views for `DiscoverySource`, `EditorialPick` (`top_picks` & `timeless_classics`), and `DiscoveryCatalogItem` (dead-link / manual suppression controls) in `backend/apps/discovery/admin.py`
- [ ] T003 [P] Add `DiscoverFeed`, `DiscoverSection`, `DiscoverCard`, `RecommendationReason`, and `DiscoverPreferences` models + `GRDB.swift` offline snapshot tables (`local_discover_sections`, `local_discover_cards`) in `ios/Packages/ReaderPodCore/Sources/`

**Checkpoint**: Database schema, Django Admin curation, and iOS core models ready.

---

## Phase 2: User Story 2 — Zero-User Cold-Start Catalog Ingestion & Curation (Priority: P1) 🎯 Foundation

### Tests for User Story 2
- [ ] T004 [P] [US2] Ingestion & Zone A isolation tests verifying RSS + Hacker News API deduplication, dead-link suppression (HTTP 404/410 & paywall conversion), and zero Zone B/C leakage in `backend/apps/discovery/tests/test_cold_start_ingestion.py`

### Implementation for User Story 2
- [ ] T005 [US2] Implement compliant RSS/Atom and official Hacker News API cold-start ingestion pipeline (reusing `001` URL canonicalizer, SSRF guard, and extraction completeness check) with language detection, topic tagging, and dead-link probing in `backend/apps/discovery/ingestion.py`
- [ ] T006 [P] [US2] Implement optional Zone A embedding generator via Cloudflare AI Gateway (`/compat`) + `openai` Python SDK with graceful fallback when embedding provider is unavailable in `backend/apps/discovery/embeddings.py`
- [ ] T007 [US2] Wire Cloudflare Cron Triggers, Queues, and Workflows for scheduled RSS/HN polling, dead-link probes, and cold-start KV snapshot refresh in `infra/workflows/discover-ingestion.ts`

**Checkpoint**: Zero-user cold-start pipeline populates fresh, deduplicated Zone A catalog items and editorial picks.

---

## Phase 3: User Story 3 — Honest Trending Aggregation & Truthful Reason Labels (Priority: P2)

### Tests for User Story 3
- [ ] T008 [P] [US3] Trending aggregation tests verifying unique-user deduplication, exponential time decay, bot-burst anomaly filtering, and explicit `"External Trending"` / `"Editorial Pick"` fallback when below threshold in `backend/apps/discovery/tests/test_trending_and_reasons.py`

### Implementation for User Story 3
- [ ] T009 [US3] Implement `POST /v1/discover/events` ingestion endpoint with `(user_id, catalog_item_id, event_type)` deduplication and anomaly filtering in `backend/apps/discovery/trending.py` and `backend/apps/discovery/api.py`
- [ ] T010 [US3] Implement scheduled trending rollup job (`24h`/`7d` decayed scores, `meets_min_threshold` gating) and Cloudflare Cron trigger in `backend/apps/discovery/trending.py` and `infra/workflows/discover-trending.ts`

**Checkpoint**: Trending section always surfaces honest, verifiable signals with zero fabricated ranks.

---

## Phase 4: User Story 4 — Explainable Personalization, "Not Interested" & Reset Controls (Priority: P2)

### Tests for User Story 4
- [ ] T011 [P] [US4] Contract & ranking tests for `GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`, `POST /v1/discover/feedback`, `GET/PATCH /v1/discover/preferences`, and `POST /v1/discover/preferences/reset` (verifying final publisher exposure per ADR-0299, immediate `"Not Interested"` exclusion, and instant reset fallback) in `backend/apps/discovery/tests/test_discover_api.py`

### Implementation for User Story 4
- [ ] T012 [US4] Implement section assembly & explainable reranker (`Top Picks`, `For You`, `Because You Read`, `Trending`, `Favorite Authors`, `Timeless Classics`) combining topic/author affinity, PlanetScale `pgvector` semantic recall, freshness decay, domain diversity caps, and truthful `RecommendationReason` generation in `backend/apps/discovery/ranking.py`
- [ ] T013 [US4] Implement Django Ninja endpoints (`GET /v1/discover/feed`, `GET /v1/discover/sections/{section_key}`, `POST /v1/discover/feedback`, `GET/PATCH /v1/discover/preferences`, `POST /v1/discover/preferences/reset`) with optional Clerk JWT on feed and required Clerk JWT on mutations in `backend/apps/discovery/api.py`

**Checkpoint**: Complete Discover API passes OpenAPI 3.1 contract, personalization, feedback, and cold-start fallback tests.

---

## Phase 5: User Story 1 — Section-Based Editorial Discover UI on iPhone & iPad (Priority: P1) 🎯 MVP

### Tests for User Story 1
- [ ] T014 [P] [US1] Swift Testing suite for `DiscoverAPIClient`, `GRDB.swift` offline Discover snapshot caching, optimistic one-tap save to `Queue`, and local `"Not Interested"` dismissal + Undo in `ios/Packages/ReaderPodCore/Tests/DiscoverStoreTests.swift`

### Implementation for User Story 1
- [ ] T015 [US1] Implement `DiscoverAPIClient` and `DiscoverStore` (syncing with `GRDB.swift` offline snapshot and `001` `Queue` import engine) in `ios/Packages/ReaderPodCore/Sources/Network/DiscoverAPIClient.swift`
- [ ] T016 [US1] Implement shared SwiftUI Discover components (`DiscoverCarouselSectionView` using `.scrollTargetBehavior(.viewAligned)` & `.containerRelativeFrame`, restrained `DiscoverCardView` with real artwork + minimal scrim + truthful reason label + one-tap Save, `NotInterestedMenu` with Undo, `DiscoverSectionDetailView` "See All", and `DiscoverSettingsView` with toggle/reset) in `ios/Apps/ReaderPodApp/SharedUI/`
- [ ] T017 [P] [US1] Wire `DiscoverTabView` into native iPhone 4-entrypoint `TabView` (`Discover`, `Inbox`, `Queue`, standalone `Search`) keeping `Inbox`/`Queue` strictly vertical in `ios/Apps/ReaderPodApp/iPhone/`
- [ ] T018 [P] [US1] Implement adaptive iPad Discover presentation inside `NavigationSplitView` (multi-column spacing, keyboard shortcuts, and "See All" adaptive grid) in `ios/Apps/ReaderPodApp/iPad/`

**Checkpoint**: Section-based Editorial Discover works end-to-end on iPhone & iPad (online, cold-start, personalized, and offline).

---

## Phase 6: Local Real Acceptance, Baselines & Converge

- [ ] T019 Verify zero-user cold start, real RSS + HN ingestion, `"Not Interested"` suppression, personalization reset, and offline Discover snapshot on real iPhone & iPad simulators/devices; record baseline freshness, domain diversity, and p50/p95 feed latency (`SC-005`)
- [ ] T020 Verify accessibility (Dynamic Type, VoiceOver carousel navigation, Dark/Light themes, Reduce Motion) and PostHog telemetry events (`SC-006`)
- [ ] T021 Run `/speckit-converge` to verify zero spec-to-implementation drift before opening feature PR

## Issue #12 — Substack RSS updates (FR-014)

- [x] T022 [US2] Record the RSS acquisition boundary, retention rules and source-specific acceptance criteria in the specification, implementation plan and data model.
- [x] T023 [US2] Use the current RSS window for hosted and verified custom-domain publications. Preserve authorship checks, canonical deduplication and stored history across refreshes.
- [x] T024 [US2] Block historical discovery, pagination, secondary fallback and new archive continuations for Substack. Check previously queued jobs and stored cursors, including mixed-source records and redelivery.
- [ ] T025 [US2] Verify feed rotation, duplicate delivery, failure recovery, retained local pages and independent progress for other sources. Record results using the [verification plan](verification-plan.md).

### Operator refresh (#12)

- [x] Add discover_free_refresh consumer, isolated snapshot, selective catalog sync and regression tests.

- [x] Verify Jev-only refresh and incremental public author decisions.

- [x] Verify full public registry replay and bulk insert semantics.

- [x] Align Jev topics and keep legacy interests usable.
- [x] Verify public-only metadata enrichment and replay.

- [x] Probe the 33 publisher candidates and additional sections with the live feed parser.
- [x] Verify daily registration, domain and date filtering, bounded refresh, and selective sync.

- [x] Verify alias resolution and bounded background read timeouts under #11.

- [x] Check selective retry, invalid parent rejection and failed-only reports.

- [x] Verify live index links, publisher binding, freshness, no destination fetch, scope isolation, fallback and sync.

### Public reading before recommendation (#11)

Prepare public bodies, verify production counts, then enforce on feed, section and related responses and reuse verified bodies on open.

### Serving verified reading (#11)

Apply identical eligibility to anonymous, personalized and related responses, including both cards and items.

### Operator public article recovery (#11)

- [x] Verify explicit BYOK credit checks and failover with a bounded, provider-specific list.
- [x] Enforce operator-only recovery, atomic limits, source checks and public HTML verification.
- [x] Isolate automatic author and brand calls. Validate with local controls and a read-only production credit query.

### Source retirement across runtimes (#11)

Check anonymous Worker outcomes, retire failed endpoints and align Django source seeding and regression tests.

### Illustrated public articles (#11)
- [x] Share optimizer image identity across the extractor and Markdown converter.
- [x] Reconcile retained figure captions against public word count declarations. Test duplicate, alt-only, truncated, short and restricted negatives.

### Jev before Firecrawl (#11)

- [x] T026 Retain public index descriptions and bind Jev reuse to the classified input in the Worker.
- [x] T027 Verify value before spending and provide a zero-cost shortlist. Bound repeat attempts by URL across days and gateway aliases.
- [x] T028 Check marked original pages anonymously and separate their display authorization from assessment.
- [x] T029 Replay admission, access and budget cases against the packaged Worker and document deployment checks.

### FR-020
- [x] D1 Add the internal public history page and eligibility checks, including exclusion tests.
- [x] D2 Integrate daily collection, resumable free reading and source validation.
- [x] D3 Share daily and rolling reservations, rank recovery and survive duplicate processing.
- [x] D4 Publish verified passing content across recommendation routes and exercise the packaged Worker.

- [x] D5 Poll eligible public author feeds with conditional requests, append only recent verified arrivals, test withdrawals, shared-site attribution, duplicate delivery and Substack RSS limits.
- [x] D6 Persist new supplemental classifications through conditional catalog feedback and validate independent release on a transient write failure.

- [x] D7 [US2] Order recent author review by arrival, isolate historical continuation and verify Rising freshness during migration, replay and ordinary publication.

- [x] D8 [US2] Pace shared author feeds across intake and honor rate-limit deadlines across consumers.

- [x] D9 [US2] Share bounded scheduled feed reads, test complete-entry recovery, UTF-8 boundaries, invalid responses and incremental acknowledgment.

- [x] D10 [US2] Derive source eligibility in one place and validate the canonical feed representation. Verify both directory routes and real RSS metadata without replaying production.

- [x] D11 [US2] Reallocate recent review slots after uniform origin denial, restore automatically, and test the bounded recent selection with shared-host aliases.

- [x] D12 [US2] Keep Jev inputs stable across asynchronous enrichment and replication, apply the decision before fetching and preserve independent final checks.

- [x] D13 [US2] Share trusted channel detection, preserve RSS-only provenance and apply the same policy at scheduled intake, metadata, reading, recovery and publication.

- [x] D14 [US2] Guard author ownership before snapshot writes, record deterministic refusals, and verify that incremental RSS works survive stale reconciliation.

- [x] D15 [US2] Preserve first-party feed permalinks and validate exact public publisher aliases without altering stored identity. Verify the bounded redirects, free and paid paths, and released body keys.

The live cutover follows the production checks in [verification-plan.md](verification-plan.md). No manual queue activation is required.

## Joined reading lifecycle

- [x] Define the joined acceptance contract and add deterministic offline regression cases.
- [ ] Validate durable eligibility, observed refresh latency, matched deployment/rollback, PostgreSQL and native interoperability; do not publish from shadow.

## Exact daily source intake readback (#298)

- [x] Add read-only command, shared settlement digest, and PostgreSQL-backed test cases.
- [ ] Run matched Linux PostgreSQL acceptance and verify a naturally completed receipt after normal protected release. Do not replay intake.

## #299: final publisher exposure

- [ ] Record failing exact published/response concentration and canonical alias cases, then enforce the shared strict maximum on daily and final Home/section output without truncating eligible history.
- [ ] Prove positive limits, sparse/empty, cross-day old unread, same-day independent repeat/concurrency, and unchanged authority/catalog/publisher access in isolated tests before protected review.

### Mixed author collections (#12)

- [x] Preserve bylines, scan past the first thousand rows, and carry incomplete status to Django.
- [x] Filter individual credits, keep coauthors and prior pages, and exercise corrections and retries.

### FR-021 · Keep the first accepted article

- [ ] D21a Exercise the real Worker paths with request counters and time travel in `infra/workers/__tests__/daily-reading.test.mjs` and serving fixtures. Prove failures against the previous implementation.
- [ ] D21b Use the existing approval in `infra/workers/daily-reading.ts` and intake consumers before any repeated work. Preserve original evidence, pending retries, withdrawals and downstream acknowledgments.
- [ ] D21c Serve the stored version in `infra/workers/public-reading.ts`, `serving-authority.ts`, `discover.ts`, `extract.ts` and `index.ts`. Cover missing data, inconsistent identities, withdrawals, duplicate imports and new admissions.
- [ ] D21d Run the Worker suite, contract and historical regression checks. Verify the cross-layer behavior independently before release.

### FR-022 · Single Owner Paywall Authority, Lawful Public Recovery & Major Media Unblocking (2026-12-23)

- [x] M1 [SDD/ADR] Update `specs/002-discover-and-cold-start/{spec.md,plan.md,tasks.md,one-owner-paywall-policy.md,metadata-extraction-separation.md,contracts/daily-reading.md,contracts/jev-recovery.md}` and add the 2026-12-23 dated addendum to `docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md` (zero unissued ADR files, zero `[NEEDS CLARIFICATION]` markers); verify with `scripts/adr-governance-check.sh` and `scripts/verify-regression-history.py --strict-labels`.
- [x] M2 [Edge/Django] Remove the legacy 17-domain shadow denylist (`KNOWN_PAYWALLED_DOMAINS` / `DEFAULT_PAYWALL_ALLOWLIST_DOMAINS`) across `infra/workers/{extract.ts,reading-catalog.ts,index.ts,canary.ts}`, `scripts/synthetic-canary.sh`, `backend/apps/extraction/{policy.py,service.py}`, `backend/apps/discovery/{supply.py,catalog_seed.py}`, `backend/apps/extended/service.py`, and `backend/apps/library/{api.py,import_processing.py}` while preserving `discover_owner_paywall.json` (`["ft.com", "washingtonpost.com", "wsj.com"]`), `EXTRACTION_DOMAIN_BLOCKLIST`, backward-compatible `paywall_policy`/`is_paywall_allowlisted` D6 fields, hardened per-article factual paywall detection (`isAccessibleForFree === false`, HTTP `401`/`402`), and `$0` extraction false-positive fixes (navbar password form, `<script>` stripping, primary-article JSON-LD scoping, same-publisher canonicals, `0.75` shortfall tolerance).
- [x] M3 [Edge] Implement lawful public Firecrawl recovery, `$0` origin fetch fixes (HTML5 `</body>`, single browser UA retry on `520`/`403`, distinct recoverable vs. non-recoverable outcomes), `requireFreeDeclaration: false`, removal of `marked -> access_conflict` deadlock, recalibrated `qualifiesForRecovery()` (`standalone >= 0.65 && composite >= 0.62`), and R2-only `hero_image_url`/`published_at` proof hydration across `infra/workers/{discover-reading.ts,firecrawl-recovery.ts,daily-reading.ts,reading-policy.ts}`, preserving 100/day, 20/day history, 1,500/30d caps, 7-day cooldown, `COST_KILL_SWITCH`, Gateway BYOK `credentials: "omit"`, and `FR-021` once-settled immutability.
- [x] M4 [Edge/Django] Implement verified host-alias & non-shared first-party subdomain parity (keeping `canonicalizeUrl()` host-preserving), safe redirects, validated UTF-8 `%XX`, DW `?maca=` / BBC `?at_*` / share & gift-token stripping, expanded `reviewedArticle()` and live-200 publisher feeds, `rss-only` contamination guard, removal of `KNOWN_PAYWALLED_DOMAINS` from `reading_candidates.py`, and the zero-migration explicit-slug `enroll_discover_sources` management command across `infra/workers/{article-address.ts,article-identity.ts,public-reading.ts,publication-index.ts,publisher-feeds.ts,discover-source-registry.ts,rss-only.ts}` and `backend/apps/discovery/{public_metadata.py,reading_candidates.py,catalog_sync_api.py,management/commands/enroll_discover_sources.py}`.
- [x] M5 [Edge] Pre-filter unpublishable rows before Jev/`feed_review_pending`, prioritize fresh (`<= 7d`) publishable items (`>= 75%` slots) while preserving backfill tiers, upgrade first-party `http://` RSS links at intake, fix `sourceCategory` and flatten inverted `qualityWeight` priors (`0.88–0.90`), rebalance `mediaBonus` (`0.08 -> 0.025`), union per-section top-ranked slices inside the existing 200-URL proof budget, and fold verified aliases in `infra/workers/{discover.ts,discover-catalog-sync.ts,discover-exposure.ts}` — preserving `FR-008`/`#820` freshness curves, `FR-021`, `ADR-0299` ceilings (no score boosts/quotas), and compiled `revision=0` defaults.
- [ ] M6 [iOS] Remove hardcoded `nonAllowlistedPaywallHosts` client overrides across `LiveWebArticleExtractor.swift`, `ReaderPodAppStore.swift`, `ReaderPodAppStore+Features.swift`, and `SourceFaviconView.swift` so factual `access_state` governs reader rendering vs. Safari handoff, tighten `isWideBannerArtwork` (`>= 1.75 -> >= 1.9`) in `ReaderModels.swift`, add permanent iOS unit tests, and run Apple diagnostic/architecture/test gates in an isolated iOS PR.
- [ ] M7 [Ops · Change-ID Gated] After M1–M6 merge and deploy, await explicit written owner approval with named Change ID, durable audit, and rollback plan (`ADR-0301`, `AGENTS.md §2–§3`) before executing production DB/policy mutations (`operating-policy` reactivation of `0016`-paused non-owner-paywall sources and `publisher_tiers` excluding `ft.com`/`washingtonpost.com`/`wsj.com`, explicit-slug `enroll_discover_sources` for verified `PUBLICATION_INDEXES`/`PUBLISHER_FEEDS`, or any `wrangler.jsonc` / two-step `discover_owner_paywall.json` update).
- [ ] M8 [Verification] Run independent blind review and full regression/contract/governance gates per PR (`tsc`, `npm test`, `extraction-regression-gate.sh`, `perf-architecture-guard.py --check --summary`, `verify-regression-history.py --strict-labels` preserving all historical test titles verbatim, `adr-governance-check.sh`, Django `ruff`/`pytest`/`contract-check.sh`, and Apple gates on M6).

### FR-023 · Owner-Gated Emergency On-Demand Discover Full Pipeline (2026-12-24)

- [x] EP1 [Edge] Extract canonical fail-closed GitHub Actions OIDC verifier (`verifyGitHubActionsOidcIdentity`) and shared dispatch/admission/queue helpers in `infra/workers/manual-discover-identity.ts` so `manual-discover-collection.ts` and `manual-discover-publish.ts` share one verifier while enforcing strictly separate `aud` and `workflow_ref` bindings.
- [x] EP2 [Edge] Implement `infra/workers/manual-discover-publish.ts` (`runManualDiscoverPublish`, `resumeManualDiscoverPublish`), export `tryClaim`/`releaseClaim` from `reading-store.ts`, `publicationFinished`/`classificationUnavailable` from `daily-reading.ts`, and `skipYieldCycleEnqueue` in `discover.ts`, and wire `discover_manual_publish` into `infra/workers/index.ts` (`queue` + `scheduled` watchdog) with zero `05:00 UTC` stalls or lease deadlocks.
- [x] EP3 [CI/Workflow] Add owner-gated `.github/workflows/readerpod-manual-discover-publish.yml` (`ReaderPod on-demand Discover full pipeline`) mirroring every protected `main`, owner-actor, Backend CI, queue-metadata, and scoped OIDC invariant from `readerpod-manual-discover-collect.yml`.
- [x] EP4 [Tests/Verification] Add comprehensive permanent coverage in `infra/workers/__tests__/manual-discover-publish.test.mjs` (full 4-stage `00:15 UTC` E2E to live `PUBLISHED_READING_KEY`, multi-hop `collection_continuation_pending` past 15-min OIDC expiry, cross-audience/workflow replay denial, already-published no-spend guard, disabled/kill-switch fail-closed receipts, and static workflow guard) and pass all required typecheck/test/governance/contract/regression gates.

### FR-024 · Discover 3-Stage Ranking Funnel, Editorial Reach Calibration & Evergreen Interleaving (2026-12-24, `ADR-1037`)

- [x] R1 [SDD/ADR] Author `docs/adr/ADR-1037-discover-three-stage-ranking-and-reach-calibration.md` (bound 1:1 to Issue `#1037`, including live `2026-12-24` diagnosis, D10 OSS evaluation, 3-stage funnel specification, and strict non-conflict with `ADR-0014`/`0291`/`0294`/`0299`/`0301`), register in `docs/adr/README.md`, update `specs/002-discover-and-cold-start/{spec.md,plan.md,tasks.md}` with `FR-024`, and verify `bash scripts/adr-governance-check.sh` exits 0.
- [x] R2 [Edge] Create cohesive deep module `infra/workers/discover-ranking.ts` implementing `EditorialReach`, calibrated 231-domain host lookup (`resolveCalibratedQualityWeight`, `resolveEditorialReach` with alias normalization and unknown-domain preservation), `isJevVerifiedForRanking`, `isFlagshipEvergreen`, `hasPositiveUserAffinityForItem`, `computeEditorialReachMultiplier`, `recommendationValueScore`, `compareRecommendationValue`, and deterministic permutation-only `interleaveDiscoverHomePools` (`[A, A, B, C]` cadence, `#1`-winner preservation, uniform per-20-card-block publisher spread across active pools with highest-ranked fallback, deferred `fatiguedTail`, cold-start 1-per-12 unaffinitized `regional_niche` deferral guard, zero `top_publishers` coupling).
- [x] R3 [Edge] Calibrate `CURATED_DISCOVER_SOURCES` `qualityWeight` (and optional `editorialReach`) in `infra/workers/discover.ts`, rebalance `scoreArticleHybridDetailed` (`0.58 / 0.42` `effectiveQuality`, `reachMultiplier`, `0.60` flagship evergreen freshness floor for `halfLifeDays >= 10`), wire `compareRecommendationValue` into `infra/workers/daily-reading.ts` replacing `compareValue`, and wire `interleaveDiscoverHomePools` into `handleDiscoverFeed` strictly BEFORE `diversifyRankedHome` (`discoverWindows`) and `prepareHomeScan`.
- [x] R4 [Tests] Add permanent unit, property, and integration tests in `infra/workers/__tests__/discover-ranking.test.mjs` covering host alias normalization, unknown-domain fallback, cold-start vs. affinity relaxation, *Works in Progress* / flagship evergreen surfacing, stale non-flagship archive ordering, 1-per-12 `regional_niche` cap + relaxation, exact 1:1 permutation identity, zero `top_publishers` coupling, `ADR-0299` exposure ceiling preservation, and `ADR-0294` cursor traversal stability; keep all existing Worker tests green with zero weakened assertions.
- [x] R5 [Verification] Run full Worker test suite, `npx --prefix infra tsc --noEmit`, `bash scripts/adr-governance-check.sh`, and a read-only BEFORE/AFTER Top 25 Home simulation against live R2 `discover/publication/v1/current.json` proving mainstream + flagship evergreen leadership and `<= 1` unaffinitized `regional_niche` card in Top 12 before independent blind review.
