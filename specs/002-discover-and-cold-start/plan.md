# Implementation Plan: Global Content Discovery, Cold Start & Explainable Ranking

**Branch**: `feat/issue-11-recommendation-engine` (`002-discover-and-cold-start`) | **Date**: 2026-12-24 (revised from 2026-12-23 / 2026-12-09 / 2026-12-07) | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `/specs/002-discover-and-cold-start/spec.md`, Constitution v1.1.0, accepted ADRs [`0001`](../../docs/adr/0001-cloudflare-django-postgresql-topology.md)–[`0006`](../../docs/adr/0006-ai-provider-cost-governance-and-routing.md), [`ADR-0011`](../../docs/adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md), [`ADR-0014`](../../docs/adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), and [`ADR-1037`](../../docs/adr/ADR-1037-discover-three-stage-ranking-and-reach-calibration.md).

**FR-019 refresh path.** Overlap the Edge feed and authenticated container as before. Request just the two Django rails the gateway consumes, keeping a separately scoped summary. Reuse the request's bounded recency candidates, fetch saved flags for rendered articles only, and avoid joining canonical article bodies into card rows. Skip composite author writes only when the live copy is identical. Keep repair for changed or aliased records. Keep the late public-reading check before merge. No new services, global user cache, migration, provider calls or permission changes.

**#405 rollout bootstrap retirement.** Remove the temporary raw-input serving fallback and the scheduler’s matching one-time copy into the official key together. Keep scheduled capture and cycle enqueue, the ordinary publisher’s validation and compare-and-set, prior official edition hold, and withdrawals. This retirement introduces no new data deletion, provider work, feature flag, or release check.

## Summary (2026-12-09 Discover V2 Revision)

Deliver ReaderPod's P0 **Discover V2** experience using the **Section-based Editorial Layout** within the strict 4-entrypoint primary navigation (`Discover`, `Inbox`, `Queue`, `Search`). On the backend and edge, run a **once-per-24h free-first content supply pipeline** (RSS/Atom, Kagi Small Web, HN API, Lobsters, Techmeme, Longreads, AL Daily, flagship publishers, curated Substack/Medium, Apple Podcasts Top Episodes, and free FxTwitter for X Articles; XWorkMind always enabled without license metadata/gates) retaining all qualified metadata (`420–700` raw daily candidate budget, `Top Picks` separated from `For You`), powered by **PlanetScale TIN BM25 + bounded SQL multi-channel candidate recall** + **TypeSafe Jev** (`typesafe-sdk`, `jev-1.14.0`, `$5/mo` hard cap, SQL rule fallback) for classification, anti-slop triage, semantic dedup, related recommendations, and optional selective personalized reranking. **Zero background generative AI** (zero Discover translation, summary, TTS, STT, embedding, Google Ranking API, or paid search). Approved author/media bibliography metadata shares the same PostgreSQL long-term catalog through an independent bounded provenance channel that is excluded from the daily recommendation/Jev candidate budget and survives author cache rotation.

## Issue #12 implementation plan for Substack RSS

Apply the [FR-014 source policy](spec.md#issue-12-acceptance-for-substack-rss) per publication. Hosted publications and custom domains verified by first-party Substack evidence use the same rules. Keep verified feed addresses intact across redirects and identity merges. A publication's transport choice must not change how unrelated sources for the same person are handled.

1. **Acquire the current feed.** Route initial enrichment, scheduled polls, revalidation, and manual refresh through native RSS. Apply existing authorship and editorial checks before merging by canonical URL. Keep the stored bibliography when the feed is empty, unchanged, unavailable or shorter than the stored history.
2. **Stop historical work at dispatch and consumption.** Exclude Substack archive candidates from new discovery, background continuation, fallback and bottom-scroll requests. Recheck persisted cursors and previously queued jobs on consumption. Ignore obsolete Substack archive work even on retry. Preserve current RSS refreshes and any eligible work for other sources in a mixed record.
3. **Preserve existing storage and readers.** Keep the current registry and catalog. The feed window constrains acquisition only. Continue to serve older stored pages through existing reader cursors and keep other platforms' continuation state. No bulk deletion of historical articles or reset of author identities is required.
4. **Measure separate populations.** Compare each Substack refresh with the eligible entries in the observed RSS snapshot. Keep previous deep-archive evidence as a historical record. Evaluate other platforms against their existing archive baselines. See the [verification plan](verification-plan.md).

## Technical Context

**Language/Version**: Swift 6 / SwiftUI (iOS 26 Liquid Glass / iPadOS 26); Python 3.12+ / Django 5.x + Django Ninja (Pydantic v2, OpenAPI 3.1); TypeScript (Cloudflare Workers / Queues / Workflows / Cron Triggers)

**Primary Dependencies (Decided per ADRs 0001–0005)**:
- **Apple Client (`ios/`)**: SwiftUI (`NavigationStack`, `ScrollView`, `LazyVStack`, `LazyHStack`, `.scrollTargetBehavior(.viewAligned)`, `.containerRelativeFrame(.horizontal, ...)`, native `TabView`, restrained Liquid Glass), `GRDB.swift` (offline Discover snapshot cache), **Clerk iOS SDK**, **PostHog iOS SDK**.
- **Backend (`backend/`)**: Python + **Django + Django Ninja** + **`typesafe-sdk==0.7.6`** (TypeSafe System One Jev client with hard budget cap and SQL rule fallback), **Clerk JWKS JWT verification**, **PostHog Django Middleware**, free **FxTwitter** server-side adapter, PlanetScale TIN BM25 lexical recall, and bounded SQL candidate queries (no `pgvector`, Vertex Embedding, external search cluster, or Google Ranking API dependency in Discover).
- **Database & Cloud (`infra/`)**: **PlanetScale for Postgres** (standard B-tree/composite indexes on `discovery_*` tables + managed TIN BM25 inverted indexes on catalog title/summary + `ArticleDecision`, `ArticlePairRelation`, `DiscoverRecommendationSnapshot`, `DiscoverDailyRunLedger`, `ProviderCallLedger`), **Cloudflare Containers + Workers**, **Cloudflare R2** (Zone A legitimate extraction/media metadata cache; **NO AI pre-warming**), **Cloudflare Cron Triggers** (`0 5 * * *` daily 24h Discover run; `*/15 * * * *` user RSS subscription poll) + Queues/Workflows (legacy `discover_prewarm` messages safely drained with zero AI calls).
- **Disabled / Excluded from Discover V2**: Google Ranking API, Vertex/Gemini Embeddings, `pgvector` ANN, Exa Search/Contents, Firecrawl Cloud, Apify, TwitterAPI.io, X Paid API, MediumAPI paid tiers, and all Discover background translation/summary/TTS/STT pre-warming (`ADR-0011`, `ADR-0014`).

**Storage**: PlanetScale for Postgres (`discovery_*` Zone A catalog/signals + Zone B user preferences/feedback) + Cloudflare R2 (`public-catalog/` Zone A assets) + Cloudflare KV (short-TTL cold-start section cache) + local `GRDB.swift` SQLite snapshot cache on iOS/iPadOS.

**Testing**: `pytest` + `pytest-django` (Django Ninja contract tests, zero-user cold-start ingestion tests, Zone A isolation tests, bot-burst trending tests, `"Not Interested"` & reset tests); Swift Testing / `XCTest` + XCUITest on real iPhone & iPad simulators/devices.

**Target Platform**: Native iOS & iPadOS (single shared Swift project); Cloudflare-first backend (zero AWS).

**Performance Goals**: Measure real baselines (`SC-005`) for `GET /v1/discover/feed` p50/p95 latency (cold-start KV hit vs. personalized bounded SQL query), catalog freshness (median age), final recommendation diversity (exact ADR-0299 ceilings), and 60/120fps carousel scrolling on real iPhone & iPad devices before locking hard production SLAs.

**Constraints**: Strict 4-tab IA; zero fabricated ranks/reasons/scores; zero Zone B/C private leakage into Zone A; zero AWS services; no always-on polling daemons; graceful degradation when Jev or external APIs fail.

**Scale/Scope**: P0 MVP supporting 0 -> 10,000 active users with catalog size of 5,000–50,000 active Zone A public articles, bounded TypeSafe Jev cost via Cloudflare AI Gateway and once-per-version persisted decisions.

## Constitution Check

*GATE: Verified against Constitution v1.1.0.*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Adopts 2026-12-07 Section-based Editorial Layout (outer vertical scroll + horizontal carousels for all 6 sections), visual restraint, strict 4-tab IA (`Discover`/`Inbox`/`Queue`/`Search`), and SwiftUI-first snapping APIs. |
| **II. iOS/iPadOS Scope & Shared Semantics** | PASS | Single shared Swift package (`ReaderPodCore`) + dedicated iPhone and iPad Discover presentation layers; no cross-platform frameworks or unplanned platform abstractions. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Discover cards reference canonical `article_id` and `detected_language`, ready for `003` translated titles/summaries and one-tap original reveal without altering locator semantics. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | Strict Zone A public-only catalog (`visibility_zone = 'public'`, `access_state = 'public_full'`); Zone B user preferences/feedback isolated per `user_id`; zero paywalled/private leakage; SSRF guards reused from `001`. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | `GRDB.swift` offline Discover snapshot; dead-link + extraction completeness gating (`HTTP 200` != completeness); truthful reason labels with honest external/editorial fallback; Dynamic Type, VoiceOver, Dark/Light, Reduce Motion; baselines measured before SLAs. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Uses Django + Django Ninja + Django Admin, PlanetScale Postgres (bounded SQL indexes), Cloudflare Containers/Workers/R2/KV/Queues/Workflows/Cron/AI Gateway, Clerk, PostHog, GRDB.swift; zero AWS; Google Ranking API kept strictly out of P0. |

## Project Structure

### Documentation (this feature)

```text
specs/002-discover-and-cold-start/
├── spec.md                       # Feature specification
├── plan.md                       # This file (aligned with Constitution v1.1.0 & ADRs 0001-0005)
├── data-model.md                 # PlanetScale Postgres bounded SQL + KV + GRDB.swift schema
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
    │   ├── models.py             # DiscoverySource, DiscoveryCatalogItem, EditorialPick, ExternalTrendSignal, PlatformEngagementSignal, UserDiscoveryPreference, UserDiscoveryFeedback
    │   ├── admin.py              # Django Admin curation UI (sources, editorial picks, timeless classics, dead-link suppression)
    │   ├── ingestion.py          # Cold-start RSS + Hacker News API ingestion, dedup, quality & dead-link checks
    │   ├── trending.py           # Privacy-respecting unique-user engagement rollup, time decay & bot filtering
    │   ├── ranking.py            # Section assembly, rule-based + bounded SQL recall, diversity/freshness rerank, honest reason labeling
    │   ├── api.py                # Django Ninja router (/v1/discover/*)
    │   └── tests/                # Contract, cold-start, Zone A isolation, trending, feedback & reset tests
    └── ingestion/                # Reuses 001 canonicalizer, SSRF guard, and Fetcher/Parser pipeline

infra/
└── workflows/
    ├── discover-ingestion.ts     # Cloudflare Cron Trigger + Queue + Workflow for RSS/HN polling & dead-link probes
    └── discover-trending.ts      # Scheduled Cloudflare Cron Trigger for trending aggregation & KV snapshot refresh
```

## Complexity Tracking

No Constitution violations requiring exception justification. Personalization intentionally uses PlanetScale Postgres TIN BM25 + bounded SQL + TypeSafe Jev + deterministic rule-based reranking (diversity, freshness, topic/author affinity) rather than introducing a bespoke ML training pipeline or unverified third-party ranking vendor at P0.

### Operator refresh (#12)

Use a queue-only trigger. Require the source directory and lifecycle data, isolate fetch bindings and persist a separate R2 snapshot for replay.

Use the existing Jev batch classifier, isolated queue bindings and internal catalog sync for incremental decisions.

Use the current R2 record on sync retry, isolate author writes and group Django inserts by unique key.

Maintain shared bilingual topic definitions, version Jev decisions, and store deterministic facets in catalog ranking features. Limit enrichment to public title and summary.

Use the existing canonical RSS parser and PostgreSQL directory merge. Register validated publisher URLs once in the Worker. Permit operators to limit an isolated Jev refresh to that fixed cohort. Keep disabled and stale feeds out of the active set. No Firecrawl, arbitrary queue URLs, new cron or seed overwrite.

Index authors once for identity lookup and give background directory requests a separate deadline from user signals.

Intersect a prior isolated Jev completion record with the fixed publisher set and live lifecycle controls. Report bounded failure codes without logging response bodies.

Use publisher-domain Bluesky handles, Bing News RSS and HN Algolia with a fixed host allowlist. Resolve only known shorteners by one HEAD, never follow the target. Use existing parser, daily budgets, lifecycle, Jev and selective R2 sync.

### Public reading before recommendation (#11)

Stage bounded queue checks on reviewed public article paths, using the shared extractor and an isolated expiring R2 cache. Verify supply before enabling the filter for both Edge and PostgreSQL recommendations. No paid fallback, user cookies or supplied HTML.

### Serving verified reading (#11)

Use the isolated body keys as a paginated R2 index and reuse the exact public extraction on open. Fail closed on stale or missing proof.

### Operator public article recovery (#11)

Expose separate internal jobs for credit inspection, a zero-spend shortlist and single-article recovery. Query team credit usage with an explicit BYOK alias, recording only slots, numeric balances and status. Accept only a SHA-256 digest mapped to the live catalog and UTC day for recovery. Use R2 conditional writes for a cross-alias daily cap, duplicate delivery protection and proof publication. Reuse the extraction guard in the ops context. Require the gateway and basic single-page HTML, with no credentials forwarded to the publisher. No change to Discover background or import budgets.

### Source retirement across runtimes (#11)

Disable restricted public polling rows via an idempotent data migration, align curated seed policy, and mark newly ingested RSS records metadata-only until extraction.

### Illustrated public articles (#11)
Share the image identity used for figure binding and deduplication. Preserve the source parameter for known optimizer paths while ignoring output sizes. Check surviving figure captions against the untouched DOM only for a public extraction that would miss the declared length threshold.

### Jev before Firecrawl (#11; amended 2026-12-23 under FR-022 below)

Retain short public descriptions from index entries without fetching the target. Use the same normalized evidence for classification, cache reuse and recovery admission. Score changes do not affect the free reading path. Validate the live catalog item before any call to the Firecrawl gateway, including balance checks. Keep the operator signature, day ledger and deployment kill switch. *(Under the 2026-12-23 `FR-022` plan below, recovery routes WAF/bot/JS/shortfall/incomplete public failures rather than subscription-marked HTML and retires the second-origin `access_conflict` confirmation deadlock.)* No new public endpoint, scheduler, database schema or credentials.

### FR-020 · Scheduled acquisition (#11)

Use the existing daily and quarter-hour Cron Triggers, authenticated Django catalog reads, R2 conditional writes, import queue and shared Jev and Firecrawl paths. New metadata remains the daily catalog. Stage a separate bounded archive selection without copying author records over their original source or changing the subscriber workflow. Use day and canonical digest to identify work. A scheduled retry resumes from stored decisions or results. Publish an independently verifiable set of approved links once the free phase is ready and again when recovery finishes. Preserve the previous verified set during acquisition within its original expiration. Disable the automated path with a single configuration gate. The Constitution Check permits this narrow owner-authorized acquisition cost under ADR-0011. No new storage service, mobile API, database schema, translation or audio processing.

The existing quarter-hour trigger stages public author RSS ahead of the 05:00 UTC release, starting at 04:00 UTC. Only previously active, uniquely attributed provenance is eligible. The Worker uses conditional RSS reads. Django admits new metadata incrementally through the existing registry after a fresh check. Daily and historical selection see the same catalog. A missed author intake resumes independently of the media release.

D7 uses a bounded, newest-first query for recent publications and retains UUID keysets only for priority and archive. The Worker persists only those two continuations. It ignores any older recent cursor and validates the response shape. Use one publication-age rule across catalog versions and content kinds for Rising. This changes no database schema, public API, or cost authorization.

D8 derives the interval from the number of feeds per platform and the available intake window. Share an absolute host cooldown in R2 only on rate limits. Parse server delays and HTTP dates with the existing origin throttle. Preserve the established isolate cap for interactive callers. Honor longer delays for unattended intake. No credentials, schema or new infrastructure.

D9 reuses the existing bounded response reader and the canonical feed parser. Separate the transport byte limit from the XML character limit. Detect overflow using one lookahead byte. Apply the existing complete-entry handling only on known truncation. Share this path for scheduled author feeds, publisher feeds and RSS indexes. Preserve HTML, personal feed import, JSON adapter and public article behavior. Constitution check passes without another service, parser, schema, privilege or budget.

The canonical parser accepts certain unterminated XML documents. Validate the scheduled XML before checkpointing with the same fast-xml-parser version used by Feedsmith. Promote the already locked MIT package to a direct dependency with no change to the installed dependency graph.

D10 defines the polling inventory once for the two Worker directory reads. Filter by source type and discovery method before interpreting the URL. Preserve authoritative withdrawal and pause flags for real feeds. Use the same normalized feed text for validation and parsing. This affects no user data, existing records, migrations, costs or public API.

### FR-020 · Recover recent review capacity (D11)

Use the settled prior selection and free receipts in R2 as the sole signal. Ask the existing private recent projection for one newest work per affected host before applying its global page bound. The usual lifecycle, eligibility, deduplication and evidence checks still govern every record. No new service, retry queue, schema or paid path.

### FR-020 · Shared article eligibility (D12–D13)

D12. Treat Jev evidence as feed-owned input. Protect the latest assessed record inside the existing conditional update and in PostgreSQL projection ordering. Keep cover data independent and do not pair revised titles with old descriptions. Use the publication predicate at the entry to body verification. Record skipped work and revalidate independently before paying or publishing.

D13. Use one channel identity test with the existing feed parser, the established directory and verified custom platform records. Persist positive custom host evidence independently of article lifetimes. Apply the same restriction on intake, pending work, redirect checks and serving. Keep daily RSS polling and non-destructive catalog replication. No new crawler, cron, paid mode, database schema or credential.

### FR-020 · Shared publication identity (D14)

Classify publication addresses before resolving a person or merging identities. Reuse normalized domains, authenticated feed provenance, person-specific evidence and exact bylines. Resolve overlapping writes transactionally. Keep ownership of daily RSS additions separate from the replaceable snapshot. Preserve normal full reconciliation for works that the snapshot owns. A single explicit ownership refusal is terminal only after the Worker records a private, idempotent quarantine receipt in R2. This change requires no new infrastructure, schema migration, client change, paid call or replay of production data.

D15. Separate transport from catalog identity. Keep one optional boolean for a first-party HTTPS feed permalink ending in a slash. Reconstruct the fetch address from the normalized key, including for metadata. Limit article redirects to a slash adjustment and one permanent change of the www prefix on a vetted first-party request. Reapply destination checks and validate the final document at its own address before binding a verified body to the original key. No general redirect traversal.

## Joined reading lifecycle

Use one [reading contract](contracts/reading-lifecycle.md) across qualification, presentation, saves, completion and private history. The server verifies origin and current permission; the client measures actual foreground interaction. No foreground refresh initiates paid intake. Do not activate the held inventory reader until durable ownership, freshness, rollback, cost and reader impact are independently proven.

## Daily intake readback (#298)

Use a management command over the existing completed ledger, sharing the authenticated ingest path's canonical final settlement digest. Use existing source review evidence for lifecycle and enrollment and omit URLs from output. Exercise the PostgreSQL-backed catalog sync and source review tests. No scheduler, authorization, or schema change.

## #299: final publisher exposure

Use one reusable integer selector and canonical publisher identity at the current daily recommendation/response boundaries. Embed the slate and same-day already-issued independent keys in the existing CAS-protected authority object, beside rather than in place of its complete eligibility `items`; use the existing closed daily report to retain completed slate history. Gate recommendation membership separately from public body authorization or explicit publisher browsing. Apply the same ceiling after egress filtering and merge, preserve opaque continuation through examined candidate windows, and verify with isolated Linux fixtures. No new service, data store, transport, compute, production record changes, or source permission changes.

### Author column collection (#12)

Use the complete byte-bounded feed parser before limiting matches. Carry original per-work credits and evidence through archive pagination. Screen the identity once, then filter individual works in order using a single lookup for historical credits. Skip destructive reconciliation for partial inputs.

### FR-021 · Preserve the first publication

Use [the existing official publication and body](first-publication.md) to distinguish admitted work from raw capture and provisional extraction. Filter completed work before assessment, metadata enrichment, eligibility lookup and dispatch. Replayed consumers and publication must also honor prior admissions. Continue source polling for new work. Remove the hourly article sweep and age-based deletion of reading bodies. Keep the existing publication compare-and-swap, apply administrator withdrawals there, and keep presentation ranking independent of stored eligibility. Serve the stored edition without a new raw-catalog, directory, classifier or publisher decision. Keep interactive account checks and fail closed on missing data.

### FR-022 · Single Owner Paywall Authority, Lawful Public Recovery & Major Media Unblocking (2026-12-23)

Deliver `FR-022` across isolated, conflict-free workstreams without adding new Django migrations, new infrastructure services, or unapproved production data writes (`AGENTS.md §2–§3`, `ADR-0011` 2026-12-23 Addendum, `ADR-0299`, `ADR-0301`):

1. **Shadow Paywall Gate Removal, Per-Article Paywall Hardening & `$0` Extraction Fixes (Edge + Django)**:
   - Empty `KNOWN_PAYWALLED_DOMAINS` and `DEFAULT_PAYWALL_ALLOWLIST_DOMAINS` in `infra/workers/extract.ts` and `backend/apps/extraction/policy.py` while keeping `backend/apps/discovery/discover_owner_paywall.json` (`["ft.com", "washingtonpost.com", "wsj.com"]`), `EXTRACTION_DOMAIN_BLOCKLIST`, and backward-compatible `paywall_policy` / `is_paywall_allowlisted` D6 wire keys intact.
   - Harden primary-article JSON-LD `isAccessibleForFree === false` (`paywall_preview`) and HTTP `402` handling across `infra/workers/extract.ts` and `backend/apps/extraction/service.py`; remove domain-only `paywall_handoff` / `decision !== "open"` short-circuits across `extract.ts`, `reading-catalog.ts`, `index.ts`, `canary.ts`, `synthetic-canary.sh`, `backend/apps/discovery/supply.py` (keep RSS candidates `metadata_only`), `catalog_seed.py`, `backend/apps/extended/service.py`, and `backend/apps/library/{api.py,import_processing.py}`.
   - Fix `$0` extraction false positives in `infra/workers/extract.ts`: strip `<script>`/`<style>`/`<noscript>`/`<template>`/`[hidden]`/`[aria-hidden="true"]` before visible-prose paywall checks, scope `form input[type="password"]` to low-prose or `<article>`/`<main>` blockers, scope `isAccessibleForFree: false` to the primary article JSON-LD node, accept same-publisher/alias `publicArticleUrl` canonicals, and apply a `0.75` shortfall tolerance for `>= 500`-word public essays.
2. **Lawful Public Firecrawl Recovery, `$0` Origin Fetch & R2 Proof Hydration (Edge)**:
   - Update `infra/workers/discover-reading.ts`, `firecrawl-recovery.ts`, `daily-reading.ts`, and `reading-policy.ts`: accept HTML5 `</body>`, perform one anonymous desktop browser `User-Agent` retry on `http_520`/`http_403`, separate recoverable (`http_403`, `http_520`, `http_429`, `bot_challenge`, `js_shell`, `shortfall`, `incomplete_html`, `transient`) from non-recoverable (`declared_paid`/`marked`, `paywall_preview`, `http_401`/`402`/`404`/`410`/`451`, `policy`, `unreviewed_path`, `< 200`-word `short_article`) outcomes, set `requireFreeDeclaration = false` on Firecrawl HTML, remove the `marked -> access_conflict` deadlock, accept safe same-publisher/alias redirects, and recalibrate `qualifiesForRecovery()` (`standalone >= 0.65 && composite >= 0.62`) inside the unchanged 100/day, 20/day history, 1,500/30d caps, 7-day cooldown, and `COST_KILL_SWITCH`.
   - Persist validated `hero_image_url` and `published_at` in R2 proof `customMetadata` during acquisition and hydrate missing fields during publication purely from existing R2 proofs (zero origin refetches, honoring `FR-021`).
3. **URL Host-Aliases, Tracking/Gift-Token Stripping, Sources & Audited Enrollment CLI (Edge + Django)**:
   - Align Edge (`article-address.ts`, `article-identity.ts`, `public-reading.ts`, `publication-index.ts`, `publisher-feeds.ts`, `discover-source-registry.ts`, `rss-only.ts`) and Django (`public_metadata.py`, `reading_candidates.py`, `catalog_sync_api.py`): verified host aliases (`bbc.co.uk <-> bbc.com`, `edition.cnn.com <-> cnn.com`, `uk.reuters.com <-> reuters.com`, `vitalik.eth.limo <-> vitalik.ca`) and non-shared first-party subdomains (keeping `canonicalizeUrl()` host-preserving), safe redirects, validated UTF-8 `%XX`, DW `?maca=` / BBC `?at_*` / share & gift-token stripping, expanded `reviewedArticle()` and live-200 publisher feeds with neutral `qualityWeight`, `rss-only` cross-host guard, and removal of `excluded |= KNOWN_PAYWALLED_DOMAINS` in `reading_candidates.py`.
   - Add an idempotent, zero-migration explicit-slug CLI (`backend/apps/discovery/management/commands/enroll_discover_sources.py`) that supports `--dry-run`/`--apply --actor --change-id`, refuses `discover_owner_paywall.json` domains, and never mutates existing `is_active=False` or `is_withdrawn=True` rows.
4. **Jev Pre-Filtering, Source Categories & Bounded Per-Section Balance (Edge)**:
   - Update `infra/workers/discover.ts`, `discover-catalog-sync.ts`, and `discover-exposure.ts`: pre-filter unpublishable rows before `needsAssessment`/`feed_review_pending`, prioritize fresh (`<= 7d`) publishable items (`>= 75%` daily Jev slots) while preserving backfill tiers, upgrade known-HTTPS first-party `http://` RSS links at intake, fix `sourceCategory` misclassifications and flatten inverted `qualityWeight` priors (`0.88–0.90`), reduce `mediaBonus` (`0.08 -> 0.025`), union per-section top-ranked slices (`deep_reads`, `five_min_reads`, `rising`) with `top_picks` within the existing 200-URL proof budget, and fold verified aliases in `discover-exposure.ts`.
   - Strictly preserve `FR-008`/`#820` freshness curves, `FR-021` once-settled immutability, `ADR-0299` publisher ceilings (no score boosts or reserved allocations), and compiled `revision=0` `operating-policy` defaults/digest.
5. **iOS Client Shadow Paywall Removal & Grid Artwork Polish (Isolated iOS PR)**:
   - Remove hardcoded `nonAllowlistedPaywallHosts` overrides in `LiveWebArticleExtractor.swift`, `ReaderPodAppStore.swift`, `ReaderPodAppStore+Features.swift`, and `SourceFaviconView.swift` so factual `access_state` governs reader rendering vs. Safari handoff while keeping offline per-article HTTP 401/402/403 and HTML paywall detection intact.
   - Tighten `isWideBannerArtwork` (`>= 1.75 -> >= 1.9`) in `ReaderModels.swift` so standard `16:9` thumbnails remain inside 2-column Discover grids.
6. **Change-ID-Gated Production DB & Runtime Policy Actions (`ADR-0301`, `AGENTS.md §2–§3`)**:
   - Keep all production mutations paused until explicit written owner approval with a named Change ID, durable audit, and rollback plan: reactivating `0016`-paused non-owner-paywall sources and configuring `publisher_tiers` (`top_publishers`/`ordinary_publishers`, excluding `ft.com`/`washingtonpost.com`/`wsj.com`) via `operating-policy`, enrolling verified `PUBLICATION_INDEXES`/`PUBLISHER_FEEDS` via `enroll_discover_sources`, and any future `wrangler.jsonc` or two-step `discover_owner_paywall.json` update.
   - **Constitution Check**: PASS across Principles I–VI (strict Zone A isolation, zero paywall bypass, zero new AWS/paid search/background AI dependencies, zero schema migrations, full backward D6 compatibility).

### FR-024 · Discover 3-Stage Ranking Funnel, Editorial Reach Calibration & Evergreen Interleaving (2026-12-24, `ADR-1037`)

Deliver `FR-024` natively inside the Cloudflare Worker ranking layer with zero new external dependencies, zero Django schema migrations, zero background AI calls (`ADR-0014`), and zero production policy/paywall mutations (`ADR-0301`):

1. **Deep Ranking Module (`infra/workers/discover-ranking.ts`)**:
   - Export `EditorialReach` (`"global_mainstream" | "flagship_longform" | "specialist_beat" | "regional_niche"`), `EDITORIAL_REACH_MULTIPLIERS` (`1.00` / `1.00` / `0.94` / `0.78`), `EFFECTIVE_QUALITY_JEV_WEIGHT = 0.58`, `EFFECTIVE_QUALITY_SOURCE_WEIGHT = 0.42`, `FLAGSHIP_EVERGREEN_MIN_QUALITY_WEIGHT = 0.92`, `FLAGSHIP_EVERGREEN_MIN_JEV_SCORE = 0.72`, `FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR = 0.60`, `STANDARD_EVERGREEN_FRESHNESS_FLOOR = 0.35`, `REGIONAL_NICHE_WINDOW_SIZE = 12`, and `REGIONAL_NICHE_COLD_START_MAX_PER_WINDOW = 1`.
   - Implement single-source normalized host calibration (`resolveCalibratedQualityWeight`, `resolveEditorialReach` via `canonicalDiscoverPublisherHost`) covering 231 normalized domains (`65` `global_mainstream`, `41` `flagship_longform`, `101` `specialist_beat`, `24` `regional_niche`) across `CURATED_DISCOVER_SOURCES`, `PUBLISHER_FEEDS`, `PUBLICATION_INDEXES`, live R2 `current.json` (including Django/PG-only outlets), `operating-policy.json`, and Django `catalog_seed.py` flagship/mainstream domains, preserving `item.quality_weight` verbatim and defaulting to `specialist_beat` (`0.94`) for unknown domains (`podcast_episode` / `podcasts.apple.com` -> `global_mainstream`).
   - Implement `isJevVerifiedForRanking(item)`, `isFlagshipEvergreen(item)`, `hasPositiveUserAffinityForItem(item, reach, preferredTopics, profile)`, `computeEditorialReachMultiplier(item, reach, preferredTopics, profile)`, `recommendationValueScore(item)`, `compareRecommendationValue(a, b)`, and `interleaveDiscoverHomePools(entries, options)`.
2. **Scoring, Source Priors & Slate Ordering Integration (`infra/workers/discover.ts`, `infra/workers/daily-reading.ts`)**:
   - Calibrate `CURATED_DISCOVER_SOURCES` `qualityWeight` (and optional `editorialReach`) in `infra/workers/discover.ts` to fix the `feedsbar_signal500` inversion (`regional_niche` calibrated at `0.68–0.76`).
   - Update `scoreArticleHybridDetailed` in `infra/workers/discover.ts` to use `resolveCalibratedQualityWeight`, `0.58 / 0.42` `effectiveQuality` weighting, `FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR = 0.60` strictly for `isFlagshipEvergreen(item)` when `halfLifeDays >= 10`, and `computeEditorialReachMultiplier` before multiplicative exposure fatigue.
   - Replace `compareValue` with `compareRecommendationValue` in `infra/workers/daily-reading.ts` so flagship `evergreen_deep` essays compete alongside fresh stories prior to `buildDiscoverRecommendations` while stale non-flagship news remains behind fresh stories and unassessed candidates use the `calibratedQw * 0.72` prior.
   - Wire `interleaveDiscoverHomePools` into `handleDiscoverFeed` (`infra/workers/discover.ts`) strictly BEFORE `diversifyRankedHome` (`discoverWindows`, `ADR-0299`) and `prepareHomeScan` (`ADR-0294`), excluding mutable R2 `profile` weights during Home Scan, enforcing cold-start interleaving under `personalization_disabled` (including Home Scan), preserving 1:1 permutation identity, `[A, A, B, C]` cadence (with `[B, A, A, C]` block-0 preservation when an unguarded Pool B flagship item legitimately wins `#1`), uniform per-20-card-block publisher spread across active pools (without fallback jumping from Pool A to lower-ranked Pool C), deferred `fatiguedTail` emission strictly after unread items, and the cold-start 1-per-12 unaffinitized `regional_niche` deferral guard.
3. **Phase 2b Extensibility & Governance Guardrails**:
   - Preserve clean integration with existing Django PlanetScale TIN BM25 (`_bm25_candidate_recall`) and GIN JSONB (`_json_metadata_candidate_recall`) recall channels in `backend/apps/discovery/service.py`.
   - Enforce zero coupling to `operatingPolicy.publisher_tiers.top_publishers` (`ADR-0299`), zero changes to `discover_owner_paywall.json` (`ADR-0301`), zero background AI (`ADR-0014`), and zero truncation of the durable pool (`ADR-0291`).
   - **Constitution Check**: PASS across Principles I–VI and `AGENTS.md §7 D10` (explicit evaluation of `twitter/the-algorithm` [AGPL-3.0 rejected], `xai-org/x-algorithm`, `TorchRec`/HSTU, `Gorse` [deferred until `>= 5,000` DAU], and `Vespa` [deferred until `> 1M` items] documented in `ADR-1037`).
