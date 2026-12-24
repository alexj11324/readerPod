# ADR-1037: Discover 3-Stage Ranking Funnel, Editorial Reach Calibration & Evergreen Interleaving

- **Status**: Accepted
- **Date**: 2026-12-24
- **Related Issue**: `#1037`
- **Owners**: Edge Discover Ranking & Discovery Architecture (`infra/workers/discover-ranking.ts`, `infra/workers/discover.ts`, `infra/workers/daily-reading.ts`, `backend/apps/discovery/service.py`)
- **Related ADRs**: [`ADR-0011`](ADR-0011-content-supply-extraction-waterfall-and-blocklist.md), [`ADR-0014`](ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), [`ADR-0031`](ADR-0031-native-first-oss-second-and-apple-gates.md), [`ADR-0291`](ADR-0291-durable-unbounded-discover-intake.md), [`ADR-0294`](ADR-0294-single-discover-pager-and-unread-ranking.md), [`ADR-0299`](ADR-0299-publisher-exposure-ceilings.md), [`ADR-0301`](ADR-0301-runtime-policy-and-durable-action-audit.md)

---

## Context

A live production audit of `discover/publication/v1/current.json` (`generated_at = 2026-12-24T01:23:46.782Z`, `daily_run_date = 2026-12-24`, **2,089** published items — 2,082 articles and 7 podcasts — across **146** unique normalized domains, with **1,706** items in `recommendations.keys`) exposed four compounding structural defects in ReaderPod's cold-start Discover Home ranking:

1. **Inverted `feedsbar_signal500` `qualityWeight` Priors & Stale Carried-Forward Weights**:
   - The `feedsbar_signal500_ccby40_live_validated_2026-12-10` source cohort assigned inflated `qualityWeight` values (`0.87–0.93`) to hyper-regional wires and niche subculture outlets — e.g., `africasacountry.com` (`0.93`), `eurozine.com` (`0.93`), `madamasr.com` (`0.93`), `vittlesmagazine.com` (`0.93`), `news.mongabay.com` (`0.92`), `thenarwhal.ca` (`0.92`), `balkaninsight.com` (`0.91`), `aspistrategist.org.au` (`0.91`), `kyivindependent.com` (`0.87`), `meduza.io` (`0.87`), `mg.co.za` (`0.87`), `hongkongfp.com` (`0.87`), and `rferl.org` (`0.87`) — equal to or higher than major US/global journalism (`cbsnews.com` `0.80–0.88`, `cnbc.com` `0.85–0.90`, `pbs.org`, `wired.com`, `time.com`, and `PUBLICATION_INDEXES` at a flat `0.85`).
   - Carried-forward historical items in R2 `current.json` retained stale ingestion-time `quality_weight` values (`theguardian.com` spanning `0.80–0.96`, `aeon.co` `0.80–0.98`, `cbsnews.com` `0.80–0.88`), proving that calibrating `CURATED_DISCOVER_SOURCES` alone is insufficient without rank-time lookup.
   - As a direct consequence, 19 live `regional_niche` domains held **415 live / 411 recommendable items (24.1% of the entire live slate)** and captured **6 of Top 20 (30%)** and **7 of Top 25 (28%)** in the cold-start Home baseline (`news.mongabay.com` `#4` & `#21`, `mg.co.za` `#13`, `kyivindependent.com` `#15`, `madamasr.com` `#18`, `thenarwhal.ca` `#19`, `hongkongfp.com` `#20`), while flagship mainstream outlets trailed far down the list (`bbc.com` `#46`, `pbs.org` `#67`, `time.com` `#140`, `cnbc.com` `#232`, `wired.com` `#249`).

2. **Hard `isArchive` Partitioning in `daily-reading.ts` (`compareValue`)**:
   - `compareValue` in `infra/workers/daily-reading.ts` sorted every candidate by `Number(isArchive(a)) - Number(isArchive(b))` before comparing quality (`isArchive(item)` triggers whenever `published_at` is `>= 7` days old or `acquisition_lane` is `"priority"` / `"archive"`).
   - On live `2026-12-24` data (989 fresh vs. 1,100 archive items), this hard partition dumped all **183** *Works in Progress* (`worksinprogress.co`, `qw = 0.97`, 174 `evergreen_deep`, 182 `isArchive`) essays to positions **#573–#2065** (past `#528+`, with only 85 surviving the 5% slate cap into `recommendations.keys`) behind every sub-7-day regional wire.
   - Combined with the `0.35` evergreen freshness floor, `flagship_longform` magazines captured only **1 of Top 20** (`themarginalian.org` `#3`), while *Aeon* (`#34`), *Quanta Magazine* (`#156`), and *Works in Progress* (`#255`) were buried far below the fold.

3. **Under-Weighted Publisher Authority vs. Freshness in `scoreArticleHybridDetailed`**:
   - Prior to this ADR, `scoreArticleHybridDetailed` (`infra/workers/discover.ts`) computed:
     ```text
     effectiveQuality = jev_composite_score * 0.72 + quality_weight * 0.28
     rawScore         = (effectiveQuality * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus) * downrankFactor
     ```
   - Publisher authority (`quality_weight`) accounted for only **`0.28 × 0.45 = 12.6%`** of `rawScore`, compared with **`35.0%`** for `freshness` (nearly a 3:1 disadvantage) and **`32.4%`** for `jev_composite_score`. Any sub-24-hour regional wire with a modest Jev score (`~0.78`) and an inflated `quality_weight` (`0.87–0.92`) trivially outscored a timeless `qw = 0.98`, `jev = 0.88` flagship essay sitting on the `0.35` freshness floor.

4. **Missing Explicit Stage Separation (Single Flat Score Sort)**:
   - Cold-start Home previously relied on a single monolithic score sort followed by publisher-ceiling windowing (`discoverWindows`). Without explicit multi-pool candidate sourcing and deterministic Home interleaving, high-cadence regional feeds flooded the top screen while evergreen flagship essays lacked predictable Home presence, and there was no clean cold-start diversity guard separating general-audience reach from reader-specific affinity.

---

## D10 Open-Source Recommender Evaluation (`AGENTS.md §7 D10`, `ADR-0031`)

Before designing a custom edge ranking module, we evaluated mature open-source recommendation architectures under D10 (`Apple Native First → Mature Permissive OSS / Existing Services Second → Bounded Custom Last`):

| Candidate | License | Evaluation & Disposition |
| :--- | :--- | :--- |
| **`twitter/the-algorithm`** | `AGPL-3.0` | **Rejected (Hard D10 Policy Prohibition)**. Strong copyleft (`AGPL-3.0`) is strictly banned for adoption or code copying under `AGENTS.md §7 D10` and `ADR-0031`. |
| **`xai-org/x-algorithm`** | `Apache-2.0` | **Rejected for Runtime Adoption (Architectural Inspiration Only)**. Built for hundreds of millions of DAU with a dense social follow graph, multi-node GPU inference clusters, and real-time social engagement features. Mismatched to ReaderPod's Cloudflare Workers + PlanetScale Postgres stack and editorial reading catalog; we adopt only its clean 3-stage Home Mixer funnel separation conceptually. |
| **Meta `TorchRec` & `generative-recommenders` (HSTU)** | `BSD-3-Clause` / `Apache-2.0` | **Rejected for Runtime Adoption**. Distributed GPU embedding-table training infrastructure and generative sequential recommendation models require massive multi-million user-interaction corpora and dedicated GPU serving infrastructure. Cannot solve cold-start editorial reach calibration or deterministic evergreen interleaving. |
| **`Gorse`** | `Apache-2.0` | **Explicitly Deferred (Future Collaborative-Filtering Recall Channel)**. Solid permissive-licensed recommender server, but collaborative filtering produces no value under cold start and cannot solve editorial reach calibration or deterministic evergreen Home interleaving on its own. **Re-evaluation Trigger**: `>= 5,000` daily active readers (`DAU`) AND dense multi-user reading/completion event matrices, subject to a dedicated Spike + ADR covering hosting cost, Zone B privacy isolation, and latency SLOs. |
| **`Vespa`** | `Apache-2.0` | **Explicitly Deferred (Corpus-Scale Search/Ranking Engine)**. Operating a dedicated Vespa cluster is unwarranted at ReaderPod's P0 catalog scale (`5,000–50,000` Zone A items), where PlanetScale Postgres managed TIN BM25 (`_bm25_candidate_recall`) + GIN JSONB (`_json_metadata_candidate_recall`) + Cloudflare Workers R2 snapshot already deliver sub-100ms retrieval. **Re-evaluation Trigger**: `> 1,000,000` active catalog items or latency/recall bottlenecks proven in PlanetScale benchmarks. |

**D10 Conclusion**: No off-the-shelf permissive recommender solves ReaderPod's exact editorial-reach calibration and evergreen interleaving gap inside a zero-background-AI Cloudflare Worker without introducing prohibitive infrastructure or copyleft violations. Therefore, ReaderPod adopts a small, pure, deterministic TypeScript module (`infra/workers/discover-ranking.ts`, zero new external dependencies, zero background AI calls) layered cleanly over the existing Cloudflare Workers + PlanetScale Postgres (`TIN BM25` + `GIN JSONB`) stack, with explicit quantitative scale triggers (`>= 5,000 DAU` for Gorse collaborative recall; `> 1,000,000` items for Vespa) to revisit external engines via Spike + ADR.

---

## Decision

Adopt the **3-Stage Edge Discover Ranking Funnel** (inspired by X Home Mixer's separation of Candidate Sourcing → Multi-Objective Scoring → Selection/Interleaving), implemented in a cohesive deep module **`infra/workers/discover-ranking.ts`** and wired into `infra/workers/discover.ts` and `infra/workers/daily-reading.ts` with **zero background AI calls**, **zero Django schema migrations**, and **zero mutations to production policy or paywall lists**.

### Stage 1 — Multi-Pool Candidate Sourcing

Stage 1 operates strictly over already-qualified, already-ADR-0299-capped serving inventory (`recommendationItems` inside `handleDiscoverFeed`) — never truncating, deleting, or filtering out eligible works from the durable Discover pool (`ADR-0291`).

1. **Three Explicit Home Pools + Deferred Fatigued Tail**:
   - **Pool A (`fresh_mainstream`)**: Non-archive (`!isArchive(item)`), non-fatigued `global_mainstream` and `flagship_longform` articles that are not already routed to Pool B (`evergreen_flagship`), prioritizing current global/US mainstream reporting and timely analysis.
   - **Pool B (`evergreen_flagship`)**: Non-fatigued high-craft evergreen essays satisfying `isFlagshipEvergreen(item)`:
     - `isJevVerifiedForRanking(item)` (`jev_assessed === true`, finite `jev_composite_score`, `jev_triage_action` not `"unassessed"`, `"downrank"`, `"uncertain"`, or `"suppress_from_discover"`)
     - `item.jev_timeliness_type === "evergreen_deep"`
     - `resolveCalibratedQualityWeight(item) >= FLAGSHIP_EVERGREEN_MIN_QUALITY_WEIGHT` (`0.92`)
     - `item.jev_composite_score >= FLAGSHIP_EVERGREEN_MIN_JEV_SCORE` (`0.72`)
     - `resolveEditorialReach(item) !== "regional_niche"`
   - **Pool C (`personalized_and_specialist`)**: Non-fatigued `specialist_beat` publications, independent writers, user-affinity specialist/regional matches, `regional_niche` reporting, and non-flagship archive items — ensuring 100% of remaining eligible candidates remain reachable.
   - **Deferred Fatigued Tail**: Exposure-fatigued items (`entry.score < entry.rawScore`, i.e., already seen/opened/saved) are routed strictly after all non-fatigued items in Stage 2 order (continuing the cold-start 1-per-12 `regional_niche` deferral guard), so cadence slots never rescue fatigued items ahead of unread articles while preserving exact 1:1 permutation identity.
2. **Phase 2b Extensibility (Django Long-Term Recall)**:
   - The 3-pool sourcing contract cleanly accommodates Phase 2b personalized candidates recalled from PostgreSQL via the existing PlanetScale TIN BM25 lexical recall (`_bm25_candidate_recall`) and GIN-indexed JSONB topic/author recall (`_json_metadata_candidate_recall`) in `backend/apps/discovery/service.py`, strictly preserving `ADR-0014` (zero background generative AI, zero embeddings/`pgvector`).

### Stage 2 — Multi-Objective Scoring & Editorial Reach Calibration

1. **Orthogonal `EditorialReach` Taxonomy & Single-Source Host Calibration (`infra/workers/discover-ranking.ts`)**:
   - Introduce:
     ```ts
     export type EditorialReach =
       | "global_mainstream"
       | "flagship_longform"
       | "specialist_beat"
       | "regional_niche";
     ```
   - Export `resolveCalibratedQualityWeight(item)` and `resolveEditorialReach(item)` backed by a single normalized-host lookup table (`canonicalDiscoverPublisherHost`, stripping `www.` and folding verified aliases such as `bbc.co.uk -> bbc.com`, `edition.cnn.com -> cnn.com`, `*.reuters.com -> reuters.com`, `vitalik.eth.limo -> vitalik.ca`).
   - Coverage spans **231** unique normalized domains (`CALIBRATED_DOMAIN_EDITORIAL_PROFILES`) — the entire 222-domain live/curated/policy union across `CURATED_DISCOVER_SOURCES`, `PUBLICATION_INDEXES`, `PUBLISHER_FEEDS`, live R2 `current.json` (including all 39 Django/PG-only domains such as `variety.com`, `cbsnews.com`, `france24.com`, `smithsonianmag.com`), and `operating-policy.json`, plus 9 Django `catalog_seed.py` flagship/mainstream domains (`hbr.org`, `vox.com`, `ourworldindata.org`, `gwern.net`, `nplusonemag.com`, `thebaffler.com`, `thenewatlantis.com`, `hedgehogreview.com`, `thedriftmag.com`) — so **both** freshly collected items **and** carried-forward items in R2 `current.json` immediately receive calibrated weights and reach without waiting for recrawl.
   - **Calibrated Buckets & Cold-Start Multipliers (`EDITORIAL_REACH_MULTIPLIERS`)**:

     | `EditorialReach` Tier | Calibrated `qualityWeight` | Cold-Start `reachMultiplier` | Affinity Relaxation | Representative Outlets (231-Domain Registry) |
     | :--- | :---: | :---: | :--- | :--- |
     | `global_mainstream` | `0.90–0.96` | `1.00` | Always `1.00` | 65 domains: BBC, Guardian, NPR, PBS, CBS News, CNBC, TIME, MIT Tech Review, TechCrunch, Variety, Al Jazeera, Semafor, DW, France 24, Smithsonian, WIRED, Scientific American, Science, Fast Company, ProPublica, NYT, Reuters, AP, Economist, Atlantic, Bloomberg, New Yorker, Nature, NYMag, Politico, Ars Technica, The Verge, HBR, Vox, `podcasts.apple.com` (`podcast_episode`) |
     | `flagship_longform` | `0.92–0.99` | `1.00` | Always `1.00` | 41 domains: Works in Progress (`0.98`), Quanta (`0.99`), Aeon (`0.98`), Paul Graham (`0.97`), Wait But Why (`0.97`), Asimov Press, Noema, Harper's, The Paris Review, NYRB, LRB, Stratechery, Asterisk, Longreads, Public Domain Review, The Marginalian, Construction Physics, Roots of Progress, The American Scholar, The Pudding, Knowable Magazine, Psyche, Our World in Data, Gwern, n+1, The Baffler |
     | `specialist_beat` | `0.80–0.90` | `0.94` | Relaxes to `1.00` on positive `source_weights[domain]` or matching preferred/profile topic | 101 domains: Simon Willison, Martin Fowler, Lil'Log, LessWrong, Astral Codex Ten, Pragmatic Engineer, Ben Evans, Dan Luu, KFF Health News, The Marshall Project, EFF, Just Security, Marginal Revolution, Carbon Brief, Yale E360, The Intercept, Responsible Statecraft, Rest of World, The Markup |
     | `regional_niche` | `0.68–0.76` | `0.78` | Relaxes to `1.00` on positive `source_weights[domain]`, matching preferred/profile topic, or positive `world`/`geopolitics` affinity | 24 domains: `meduza.io`, `mg.co.za`, `kyivindependent.com`, `themoscowtimes.com`, `news.mongabay.com`, `rferl.org`, `thequietus.com`, `balkaninsight.com`, `hongkongfp.com`, `aspistrategist.org.au`, `thenarwhal.ca`, `africasacountry.com`, `globalvoices.org`, `eurozine.com`, `dialogue.earth`, `betakit.com`, `madamasr.com`, `twocoatsofpaint.com`, `cleanenergywire.org`, `thenewhumanitarian.org`, `vittlesmagazine.com`, `aquariumdrunkard.com`, `3ammagazine.com`, `angrymetalguy.com` |

   - **Unknown-Domain & Synthetic-Fixture Fallback Invariant**:
     - Domains absent from the calibration table default to `editorialReach = "specialist_beat"` (`0.94`, **never** `regional_niche` `0.78`) and **preserve `item.quality_weight` verbatim** (never substituting an arbitrary constant such as `0.85`). This guarantees deterministic behavior for newly added feeds and preserves all historical freshness/half-life property tests (`essays.example.org` with `qw = 0`, `news.example.org` 48h breaking-news half-life delta `> 0.2`).
     - Podcast episodes (`item.content_kind === "podcast_episode"` or `podcasts.apple.com`) resolve to `global_mainstream` (`1.00`).
   - Also update `CURATED_DISCOVER_SOURCES` in `infra/workers/discover.ts` so source definitions match the calibrated `qualityWeight` (and optional `editorialReach`) at intake time.

2. **Scoring Formula Rebalance in `scoreArticleHybridDetailed` (`infra/workers/discover.ts`)**:
   - Constants exported from `infra/workers/discover-ranking.ts`:
     - `EFFECTIVE_QUALITY_JEV_WEIGHT = 0.58`
     - `EFFECTIVE_QUALITY_SOURCE_WEIGHT = 0.42`
     - `FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR = 0.60` (vs. `STANDARD_EVERGREEN_FRESHNESS_FLOOR = 0.35`)
   - Updated scoring equations:
     ```ts
     const calibratedQw = resolveCalibratedQualityWeight(item);
     const reach = resolveEditorialReach(item);
     const reachMultiplier = computeEditorialReachMultiplier(item, reach, preferredTopics, profile);

     const evergreenFloor =
       item.jev_timeliness_type === "evergreen_deep" && halfLifeDays >= 10
         ? isFlagshipEvergreen(item)
           ? FLAGSHIP_EVERGREEN_FRESHNESS_FLOOR // 0.60
           : STANDARD_EVERGREEN_FRESHNESS_FLOOR // 0.35
         : 0;

     const effectiveQuality = isJevVerified
       ? item.jev_composite_score! * 0.58 + calibratedQw * 0.42
       : calibratedQw * 0.72;

     const rawScore = Math.max(
       0.01,
       (effectiveQuality * 0.45 + freshness * 0.35 + topicBoost * 0.25 + sourceAffinity + mediaBonus) *
         downrankFactor *
         reachMultiplier
     );
     ```
   - **Impact**: Publisher authority rises from `12.6%` (`0.28 × 0.45`) to `18.9%` (`0.42 × 0.45`) of `rawScore` while `jev_composite_score` remains the primary quality signal at `26.1%` (`0.58 × 0.45`). Multiplicative exposure fatigue (`rawScore * (1 - fatigueFactor)`) remains strictly downstream of `rawScore`. Short-horizon sections (`rising` = 3d, `five_min_reads` = 7d, where `halfLifeDays < 10`) keep `evergreenFloor = 0` and all `FR-008` half-lives (`breaking_news` 48h, `timely_discussion` 21d, `evergreen_deep` 45d) remain unchanged.

3. **Daily Slate Ordering Upgrade (`compareRecommendationValue` in `infra/workers/daily-reading.ts`)**:
   - Export `compareRecommendationValue(a, b)` from `infra/workers/discover-ranking.ts` and wire it into `infra/workers/daily-reading.ts` replacing `compareValue`.
   - Partition flag: `isNonFlagshipArchive(item) = isArchive(item) && !isFlagshipEvergreen(item)`.
     - Flagship `evergreen_deep` essays (`isFlagshipEvergreen(item) === true`) compete directly alongside fresh (`< 7d`) articles rather than being hard-dumped behind 500+ regional wires.
     - Stale non-flagship news and ordinary archive items (`isArchive(item) && !isFlagshipEvergreen(item)`, including synthetic fixtures with `qw < 0.92`) remain strictly behind fresh articles.
   - Within each partition, sort descending by `recommendationValueScore(item)` (`effectiveQuality * coldStartReachMultiplier * downrankFactor`, using the same `isJevVerifiedForRanking` prior `calibratedQw * 0.72` for unassessed candidates so unassessed items cannot invert above verified peers), breaking ties deterministically by `a.canonical_url.localeCompare(b.canonical_url)`.

### Stage 3 — Deterministic 3-Pool Home Interleaving & Diversity Guard

Export `interleaveDiscoverHomePools(entries, options)` from `infra/workers/discover-ranking.ts` and invoke it inside `handleDiscoverFeed` (`infra/workers/discover.ts`) **strictly BEFORE** `diversifyRankedHome` (`discoverWindows`, `ADR-0299`) and **strictly BEFORE** `prepareHomeScan` (`ADR-0294`).

1. **Pure Deterministic 1:1 Permutation Invariant**:
   - `output.length === entries.length` with exact 1:1 multiset preservation: **zero dropped items**, **zero duplicated items**, and **zero forced padding** when any pool is empty.
   - Completely deterministic for identical inputs (`entries`, `preferredTopics`, `profile`).
2. **Repeating 4-Card Block Cadence (`[A, A, B, C]`) & Deferred Fatigued Tail**:
   - Emits repeating 4-card blocks targeting `[fresh_mainstream, fresh_mainstream, evergreen_flagship, personalized_and_specialist]` over non-fatigued items, with graceful highest-ranked fallback across remaining non-empty pools when a pool empties (selecting the highest-ranked remaining pool first so fallback never jumps from unread Pool A to lower-ranked Pool C solely for publisher spread), followed by the deferred exposure-fatigued tail (`entry.score < entry.rawScore`) in Stage 2 order.
   - Applies uniform per-20-card-block publisher spread across active pools (completely independent of `operatingPolicy.publisher_tiers.top_publishers`) so downstream `discoverWindows` (`ADR-0299`) does not collapse consecutive essays from a single publisher out of the first window.
   - **Legitimate `#1` Preservation Safeguard**: When the highest-ranked non-fatigued item lands in Pool B and is unguarded (legitimate `#1` winner, e.g., flagship-led catalogs or authenticated fatigue-rotation baselines), block 0 opens with `[B, A, A, C]` rather than artificially demoting the `#1` item, while defaulting to `[A, A, B, C]` whenever Pool A leads (the normal live case).
   - **Home Scan & `personalization_disabled` Stability**: During Home Scan (`X-ReaderPod-Discover-Scan`), mutable R2 `profile` weights are excluded from interleaving so mid-scan opens/saves cannot shift `rankedHome` and invalidate `home.1.*` cursors; when `personalization_state === "personalization_disabled"`, both regular Home loads and Home Scan requests enforce cold-start interleaving (`preferredTopics = empty`, `profile = null`).
3. **Cold-Start `regional_niche` Window Diversity Guard**:
   - Constants: `REGIONAL_NICHE_WINDOW_SIZE = 12`, `REGIONAL_NICHE_COLD_START_MAX_PER_WINDOW = 1`.
   - When the reader lacks positive affinity for a `regional_niche` item (`!hasPositiveUserAffinityForItem(item, "regional_niche", preferredTopics, profile)`), at most **1** such item may appear per 12-card Home window; excess unaffinitized `regional_niche` items are deferred to subsequent windows (never dropped).
   - When the reader has explicit positive source affinity (`source_weights[domain] > 0`), matching topic preference/weight, or `world`/`geopolitics` affinity, the `regional_niche` cap relaxes automatically.

---

## Non-Conflict & Governance Invariants

| Governed ADR | Non-Conflict Contract & Enforced Invariant |
| :--- | :--- |
| **`ADR-0014`** (Zero Background AI) | **Zero background AI calls.** All 3 stages run deterministically in Worker CPU memory using persisted Jev features, static calibrated source metadata, and existing user signal profiles. Zero translation, summary, TTS, STT, embedding, paid search, or additional Jev requests are emitted on cron, queue, feed, refresh, open, or save paths. |
| **`ADR-0291`** (Durable Unbounded Pool) | **Zero intake or pool truncation.** Stage 1–3 operates exclusively at display/slate ordering time over already-qualified items. No daily, source, age, or global cap is introduced; unshown qualified works stay durable in the pool and reachable via pagination or subsequent editions. |
| **`ADR-0294`** (Single Discover Pager & Bounded Serving) | **Cursor stability & full traversal preserved.** `interleaveDiscoverHomePools` executes deterministically before `discoverWindows` and `prepareHomeScan`. Opaque `home.1.*` continuation tokens hash the final post-interleave, post-ceiling `rankedHome` ordering, preserving 0-skip / 0-duplicate full traversal, bounded per-request R2 HEAD proofs, and account-scoped read suppression. |
| **`ADR-0299`** (Hard Publisher Exposure Ceilings) | **Strict orthogonal separation (CRITICAL).** `editorialReach` and `qualityWeight` are source-directory editorial attributes completely independent of `operating-policy.json` `publisher_tiers.top_publishers` / `ordinary_publishers`. **NO score boost, NO minimum allocation, NO reserved quota, and NO excluded-publisher exception is tied to `top_publishers`.** Both `buildDiscoverRecommendations` (daily slate) and `discoverWindows` (20-card Home windows) execute strictly downstream of Stage 2 & Stage 3 and enforce the exact hard 5% ordinary / 10% designated leading publisher ceilings and `independent_daily_cap: 2` with zero upward rounding and zero forced padding. |
| **`ADR-0301`** (Runtime Policy & Owner Paywall Authority) | **Zero policy/paywall/DB mutations.** `backend/apps/discovery/discover_owner_paywall.json` (`["ft.com", "washingtonpost.com", "wsj.com"]`), `discover/policy/v1/operating-policy.json`, and `APPLIED_MIGRATION_SOURCE` remain untouched. No shadow allow/deny list is created; ranking calibration never grants access or overrides paywall or lifecycle exclusions. |

---

## Consequences

### Positive
- Cold-start Discover Home reliably leads with major US/global mainstream journalism interleaved with flagship evergreen essays (*Works in Progress*, *Aeon*, *Quanta*, *Public Domain Review*, *The Marginalian*, *Noema*, *Asimov Press*), while limiting unaffinitized hyper-regional/niche outlets to at most 1 card per 12-card Home window.
- Carried-forward historical articles in R2 `current.json` immediately benefit from rank-time calibration via `resolveCalibratedQualityWeight` and `resolveEditorialReach` without forcing origin refetches (`FR-021`) or re-running Jev (`ADR-0014`).
- Readers who explicitly follow or prefer `specialist_beat` or `regional_niche` sources/topics (`world`, `geopolitics`, or specific domains) automatically relax cold-start reach multipliers and window caps to `1.00`, preserving personalized discovery without filter bubbles.

### Trade-Offs & Operational Commitments
- **Calibration Maintenance**: Newly enrolled curated publishers should declare calibrated `qualityWeight` and `editorialReach` in `CURATED_DISCOVER_SOURCES` and `infra/workers/discover-ranking.ts`; uncatalogued domains fail safely to `specialist_beat` (`0.94`) while preserving `item.quality_weight`.
- **Permanent Automated Verification**: Enforced on every PR via `infra/workers/__tests__/discover-ranking.test.mjs` (unit, property, cold-start vs. affinity relaxation, Works in Progress surfacing, 1-per-12 `regional_niche` guard, exact 1:1 permutation identity, zero `top_publishers` coupling) alongside all existing `ADR-0294`, `ADR-0299`, `FR-008`, and `daily-reading` regression suites without weakening any historical assertion.
- **Scale Revisit Gate**: Re-evaluate `Gorse` collaborative-filtering recall at `>= 5,000` DAU with dense multi-user reading histories and `Vespa` at `> 1,000,000` catalog items, each via dedicated Spike + ADR.
