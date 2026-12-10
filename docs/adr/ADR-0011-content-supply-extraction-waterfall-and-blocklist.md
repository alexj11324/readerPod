# ADR-0011: Discover V2 Free-First Content Supply, Extraction Waterfall, TypeSafe Jev Decisions & Paywall Allowlist Policy

- **Status**: Accepted (2026-12-09 Discover V2 Revision — Supersedes 2026-12-08 pgvector / Google Ranking / Paid-Search Defaults)
- **Date**: 2026-12-09 (originally 2026-12-08)
- **Related Issue**: `#11`
- **Related Spec**: `#1`, `#5`, `#7`, `#8`, `#9`, `#14`, `specs/001-article-import-and-library/spec.md`, `specs/002-discover-and-cold-start/spec.md`
- **Extends**: `docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md`, `docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md`, `docs/adr/0006-ai-provider-cost-governance-and-routing.md`
- **Owners**: Backend / Content Extraction & Discovery Engineering

## Context

ReaderPod's Matter-first Discover experience requires a sustainable, legally compliant, low-cost global content supply and recommendation architecture. On 2026-12-09, Issues `#1`, `#5`, `#7`, `#8`, `#9`, `#11`, and `#14` established binding **Discover V2** product and cost constraints that supersede earlier 2026-12-08 assumptions (`pgvector` HNSW, Vertex/Gemini Embeddings, Google Discovery Engine Ranking API, paid web search/scraping defaults, and Discover background AI pre-warming):

1. **Discover is low-cost content discovery & recommendation — NOT a pre-generated content service.**
2. **24-hour uniform cadence**: Every active public Discover source is collected **once every 24 hours** via a single daily Cron + bounded Queue fan-out (idempotent by `source_id + daily_run_date`; bounded failure retries are not extra collection cycles).
3. **Full qualified catalog retention**: Budget assumption is **420–700 raw daily candidates** (articles + podcast episodes, including cross-source/cross-day duplicates). All qualified, permitted metadata is retained in PostgreSQL (`discovery_catalog_item`) rather than truncating the catalog to 20–30 curated picks. `Top Picks` is a showcase subset (5–10 diverse items/day), NEVER the sole candidate pool for `For You`.
4. **Zero Background Generative AI in Discover**: Discover cards display original-language titles and publisher descriptions (omitted when absent — never LLM-synthesized). Background translation (including Batch API), AI summary generation, full-article TTS (including free Aria, Fish, MiMo, Edge TTS), Podcast STT, embeddings, and paid web search are **strictly prohibited** in Discover background pipelines and MUST NOT trigger on save, open, refresh, or sync. User-initiated on-demand Reader/Folio translation, summary, Q&A, TTS, and STT remain intact under `#5`/`#7`/`#8`/`#14`.
5. **TypeSafe Jev is the sole default paid third-party model/API for Discover**, with an initial shared hard budget cap of **$5.00/month** (projected `$1.41–$2.90/month` at `$0.042/Mtok` input, `$0` output).

## Constitution & Constraint Check

- **Matter-first & Native iOS/iPadOS Scope**: Yes. Preserves Section-based Editorial Discover and native Swift/SwiftUI client contracts without cross-platform frameworks.
- **Cloudflare-First / Zero-AWS Policy**: Yes. Cloudflare Workers + single daily 24h Cron + Queues/Workflows + R2 + on-demand Linux Containers (Django & candidate Firecrawl Local) + PlanetScale PostgreSQL. Zero AWS services.
- **Three-Zone Privacy & Copyright Isolation**: Yes. Public Zone A catalog metadata remains strictly isolated from Zone B private library records and Zone C authorized captures. No paywall bypass, no credential sharing, no unauthorized commercial scraping.

## Decided Direction vs. Unverified Candidates & Blockers

### Decided Baseline (Active 2026-12-09)
1. **Backend & Storage**: **Python Django + Django Ninja** + **PlanetScale PostgreSQL** (standard B-tree/composite indexes on `published_at`, `discovered_at`, `triage_action`, `source_domain`, `detected_language`, `content_kind`, `rights_state` — **no `pgvector` HNSW or vector DB prerequisite for Discover V2**). Legacy embedding vector runtime code, schema columns, and pgvector indexes are removed after migration `0008_remove_discover_source_license_gate`; there is no parallel embedding/ranking path.
2. **Free-First Content Discovery Supply (24h Daily Cron)**:
   - **Independent Blogs**: Kagi Small Web Atom feed (`https://kagi.com/api/v1/smallweb/feed/`, live-verified HTTP 200), curated independent author RSS feeds.
   - **Cross-Media Curated**: Longreads (`https://longreads.com/feed/`, live-verified HTTP 200), Arts & Letters Daily (`https://www.aldaily.com/feed/`, live-verified HTTP 200), Techmeme (`https://www.techmeme.com/feed.xml`, live-verified HTTP 200).
   - **Tech Communities**: Hacker News official Firebase API (`topstories.json` + item API, live-verified HTTP 200), Lobsters RSS (`https://lobste.rs/rss`, live-verified HTTP 200).
   - **Traditional Publishers & Newsletters**: Flagship RSS/Atom feeds (Aeon, Psyche, Quanta Magazine, Works in Progress, The Guardian Long Read, Noema, MIT Technology Review, Ars Technica, Our World in Data, MIT Press Reader, curated Substack/Medium feeds). Non-allowlisted paywalled publishers (`wsj.com`, `ft.com`, `economist.com`, `newyorker.com`, `theatlantic.com`, etc.) are restricted to lawful `metadata_only` discovery links or handoff — NEVER scraped past paywalls.
   - **Popular Podcast Episodes**: Apple Podcasts Top Episodes JSON (`https://rss.marketingtools.apple.com/api/v2/us/podcasts/top/25/podcast-episodes.json`, live-verified HTTP 200, 25 episode-level items) + optional iTunes Lookup (`itunes.apple.com/lookup?id=...`) to resolve official RSS enclosure URLs. Deduplicated by episode GUID + feed identity; original audio streamed directly without mirroring or STT/TTS pre-generation.
   - **X Articles (XWorkMind)**: Enabled (`is_active = True`, `adapter = "xworkmind_ranking"`) per 2026-12-09 owner directive, with zero license metadata or license gate. Live SSR + RSC parser (`parseXWorkMindRankingsHtml` / `parse_xworkmind_rankings_html`) extracts all 100 ranked overseas X Articles (title, `@handle`, bookmarks, cover image, `https://x.com/<handle>/status/<id>`) in a single HTTP GET, with full article body resolved on demand via free FxTwitter (`api.fxtwitter.com`).
3. **Free-First Extraction Waterfall**:
   - **Pre-Fetch Gate**: SSRF guard (`assert_safe_public_url`) → Admin Domain Blocklist (`EXTRACTION_DOMAIN_BLOCKLIST`) → Paywall Allowlist Policy (`KNOWN_PAYWALLED_DOMAINS` vs `PAYWALL_ALLOWLIST_DOMAINS`, default `["nytimes.com"]`). Re-evaluated after redirects.
   - **Stage 0**: Authorized Zone A R2 cache (`cache/extract/v1/<sha256(url)>.json`, 24h TTL).
   - **Stage 1a (X Posts & X Articles)**: Free **FxTwitter JSON API** (`https://api.fxtwitter.com/<screen_name>/status/<status_id>`) implemented server-side in both Cloudflare Edge (`infra/workers/extract.ts`) and Django (`backend/apps/extraction/service.py`), matching the Draft.js / media / cover / quote contract of `LiveWebArticleExtractor.swift`. Live-verified HTTP 200 on 2026-12-09 (`505` Draft.js blocks, `20` media entities, `cover_media`, `tweet.article` detection). On FxTwitter outage/429, retain metadata or skip — **zero automatic fallback** to TwitterAPI.io, X paid API, Firecrawl Cloud, Exa, or Apify.
   - **Stage 1b (Standard Web)**: Workers `fetch` + the shared Defuddle/LinkeDOM origin extraction contract (`metadata_only` for catalog completion; full-content only on explicit user import/read), with `@mozilla/readability` retained solely as the full-body safety fallback. Discover MUST NOT maintain an independent regex/OpenGraph parser. Django `DirectHTTPFetcher` + `SemanticHTMLParser` remains only the resilience fallback behind the Edge SSOT (`$0` API fee).
   - **Stage 2a (On-Demand Container)**: **Firecrawl Local** (`FIRECRAWL_LOCAL_URL` pointing strictly to private/local container — explicitly rejects `api.firecrawl.dev` cloud endpoints).
   - **Stage 2b (Bounded Dynamic Rendering)**: **Cloudflare Browser Run** (`CF_BROWSER_RUN_URL`, bounded timeout & budget) only for permitted dynamic pages when Stage 1 + Firecrawl Local yield thin content.
   - **Stage 3 (Paid Cloud Fallback — Disabled by Default)**: Exa Contents, Firecrawl Cloud, Apify, TwitterAPI.io, X Paid API, MediumAPI paid tiers, and BuzzSumo/NewsWhip are **disabled by default** (`ALLOW_PAID_EXTRACTION_FALLBACK=false`, `DISCOVER_ALLOW_PAID_SEARCH=false`). Paid fallbacks NEVER execute automatically on free-channel failure and are strictly barred from Discover background jobs.
4. **TypeSafe Jev System One Decision Engine (`backend/apps/discovery/jev/` & `infra/workers/jev.ts`)**:
   - Official TypeSafe Agent Skill (`typesafe-ai` from `github.com/typesafe-ai/skills`, commit `302eea662c54bca6730873fe245bec1d69ebc23d`) installed at `.agents/skills/typesafe-ai/SKILL.md`.
   - Edge client (`infra/workers/jev.ts`) calls Cloudflare's native Workers AI Binding **`env.AI.run("typesafe/jev-1.14.0", { state, questions }, { gateway: { id: "readerpod-ai-gateway" } })`**, automatically using the built-in `TypeSafe AI` provider key (`alias: "default"`) stored in Cloudflare AI Gateway without duplicating a Custom Provider; Django (`backend/apps/discovery/jev/client.py`, `typesafe-sdk==0.7.6`) supports Cloudflare unified `/accounts/{account_id}/ai/run` (`cf-aig-gateway-id: readerpod-ai-gateway`) or direct `TYPESAFE_API_KEY` (`$0.042/Mtok` input, `$0` output, 64k per-request / 32k per-question default context).
   - **Judgments from Jev, Decisions in Code**: Bundled atomic `Noul` / `Choice` / `Score` questions (with companion `Noul` for null/unknown cases) evaluated once per `(catalog_item, content_version, evidence_level, question_set_version)` and persisted in PostgreSQL (`ArticleDecision`, `ArticlePairRelation`).
   - **Bounded SQL Recall + Deterministic Truth Tables**:
     - Article Intelligence (topic classification, content type, depth, timeliness, promotional/SEO slop detection) → code truth table (`pass`, `downrank`, `suppress_from_discover`, `uncertain`) + versioned composite score. High-precision gate (`>= 98%`) required before enabling auto-suppress; `metadata_only` items are never penalized solely for lacking full text.
     - Semantic Deduplication (`ArticlePairRelation`, 5–20 SQL-bounded recent candidates per item — never O(N²)): classifies `duplicate` / `same_event` / `complementary` / `same_topic` / `unrelated` / `insufficient_evidence`; folds ONLY validated high-precision duplicates, groups `same_event`, never overwrites provenance or performs transitive A-B-C merges.
     - Bounded SQL recall (`LIMIT <= 150`, indexed columns, zero Python full-table scans) + optional selective personalized reranking (anonymized interest profile only — zero `user_id` or Zone B/C private content sent to Jev).
   - **Fail-Closed Budget & Degradation**: Shared monthly hard cap `$5.00/mo` (`JEV_MONTHLY_BUDGET_USD`). Missing `TYPESAFE_API_KEY`, exhausted budget, HTTP 429, or upstream errors degrade cleanly to deterministic SQL rules + latest valid `DiscoverRecommendationSnapshot` with **zero paid fallback**.

### Unverified Candidates & Remaining Operational Verifications
1. **TypeSafe Jev Calibration on 500–1,000 Labeled Articles**: Live routing via Cloudflare AI Gateway (`readerpod-ai-gateway/typesafe`) is verified in production; full 500–1,000 stratified labeled calibration confirming anti-slop & dedup precision `>= 0.98` remains required before raising auto-suppress/auto-fold aggressiveness.
2. **Firecrawl Local on Cloudflare Containers**: Real Linux container deployment on Cloudflare Containers (CPU/memory limits, cold-start latency, idle sleep behavior, actual CF billing) remains an open spike prior to enabling `FIRECRAWL_LOCAL_URL`.
3. **FxTwitter Long-Term Stability & Rate Limits**: Live server-side extraction succeeded (`HTTP 200`, 505 Draft.js blocks); monitor 24h cadence rate limits in production and degrade gracefully without paid X API fallback.
4. **7-Day Production-Equivalent Live Run**: Offline 7-day request-trace simulation gate is automated and passing; actual 7-day production wall-clock run with Cloudflare AI Gateway / Worker logs is required before final sign-off.

## Verification Plan & Acceptance Criteria

1. **Zero-Background-AI & Free-First Audit**: Automated 7-day simulation + unit/integration suites verify `0` Discover calls to translation, summary, TTS, STT, embedding, Google Ranking API, Exa Search, Firecrawl Cloud, Apify, and paid X APIs across daily collection, save, open, refresh, and sync.
2. **Idempotent 24h Cron & SQL Bounded Recall**: Verify per-source 24h idempotency, zero duplicate Jev classifications on duplicate candidates, zero license-based source skipping (XWorkMind always active when operationally enabled), and SQL `LIMIT` bounded recall without full-table Python scans.
3. **FxTwitter Server-Side Contract**: Verify X Long Article (`tweet.article` Draft.js blocks + media + cover) and X Post/Quote extraction in both Cloudflare Edge (`infra/workers/extract.ts`) and Django (`backend/apps/extraction/service.py`), plus graceful non-paid fallback on FxTwitter 429/5xx.
4. **Offline Eval Gate**: Compute classification macro-F1, anti-slop precision/recall, semantic dedup precision/recall, NDCG@10, Recall@20, and domain diversity across deterministic fixtures in `backend/apps/discovery/evals.py`.

## Consequences

- **Positive**: Drops shared Discover API spend to `$1.41–$2.90/mo` (capped at `$5/mo`), eliminates `$0`-disguised background AI burn and vector-DB coupling, honors publisher/platform legal boundaries, and keeps all on-demand Reader/Folio/Translation/TTS/STT features intact.
- **Trade-offs**: Cold-start Discover displays original-language titles/descriptions rather than auto-translated cards; live Jev quality/cost numbers require a funded `TYPESAFE_API_KEY` before flipping from SQL rule fallback to live Jev inference.
