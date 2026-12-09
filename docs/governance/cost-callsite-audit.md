# ReaderPod Gate D — Full Outbound Callsite Cost Audit & Governance Registry

- **Related Issues**: `#32` (Gate D Cost, Pricing & StoreKit Hard Constraints), `#28` (Master QA & Governance Epic), `#5`, `#6`, `#7`, `#8`, `#9`, `#11`, `#14`
- **Architecture Reference**: [ADR 0006](../adr/0006-ai-provider-cost-governance-and-routing.md), [ADR 0004](../adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md), [ADR-0011](../adr/ADR-0011-content-supply-extraction-waterfall-and-blocklist.md), [ADR-0014](../adr/ADR-0014-zone-a-discover-r2-prewarm-tts-and-video-cdn.md), [ADR-0020](../adr/ADR-0020-author-registry-rsshub-firecrawl.md), [ADR-0021](../adr/ADR-0021-publisher-brand-registry-r2-and-firecrawl.md)
- **Single Source of Truth (SSOT)**:
  - Machine-readable pricing/quota/promo registry: `backend/apps/core/provider_pricing_registry.json`
  - Backend SSOT & Atomic Budget Admission: `backend/apps/core/provider_governance.py`
  - Edge Worker mirror & Discover `#11` guard (parity-tested): `infra/workers/cost-budget-guard.ts`
  - Reproducible dry-run unit economics generator: `backend/scripts/unit_economics_report.py`
- **Audit Verified At**: `2026-12-09`
- **Live Cloud Billing Status**: `unknown_requires_readonly_billing_token` (zero fabricated production invoice figures; zero unapproved production dollar caps invented beyond the already-approved Issue `#11` Discover Jev `$5.00/mo` cap).

---

## 1. Executive Summary & Audit Status Legend

Every outbound network, AI, media, storage, database, queue, container, telemetry, and CI callsite across `backend/`, `infra/workers/`, `infra/workflows/`, `ios/Apps/ReaderPodApp/`, `ios/Apps/ShareExtension/`, `ios/Packages/ReaderPodCore/`, and `.github/workflows/` has been audited and assigned one of three canonical statuses:

| Status | Meaning |
|---|---|
| `gated` | Protected by an enforced fail-closed policy, explicit opt-in flag, budget/quota cap, kill-switch, or disabled-by-default tombstone prior to this PR. |
| `fixed_in_this_pr` | Previously ungated or under-guarded callsite/invariant hardened in Gate D (`#32`) with automated negative-example tests. |
| `read_only_free` | Zero-unit-cost public/read-only HTTP, RSS, local parsing, or non-billing path (still bounded by timeouts/SSRF/rate-limits; self-hosted compute metered separately). |

### Key Gaps Closed in This PR (`fixed_in_this_pr`)

1. **Folio AI Backend (`backend/apps/ai_companion/service.py` & `api.py`)**: Previously checked per-user message count (`check_co_reader_quota`) without invoking `assert_billing_allowed` or a pre-call budget reservation, and computed token costs with hardcoded float literals. Now wired directly into `assert_billing_allowed` + atomic `BudgetAdmission.reserve_budget(...)` / idempotent `reconcile_reservation(...)` with Cloudflare AI Gateway URL enforcement, timeout/error refunds, and exact micro-USD registry pricing.
2. **Zone B/C Private Cache Key Fail-Closed Guard (`backend/apps/core/provider_governance.py` & `infra/workers/cost-budget-guard.ts`)**: `build_scoped_cache_key` previously fell back to `zone_c:user:anonymous` if `owner_user_id` was omitted on a private item. Now fails closed (`ValueError` / `EdgeBudgetAdmissionError`) whenever a non-public cache key lacks a non-empty `owner_user_id`.
3. **Single Budget Admission Contract & Machine-Readable Pricing SSOT (`provider_pricing_registry.json`, `provider_governance.py`, `cost-budget-guard.ts`)**: Unified exact integer micro-USD accounting (`1 USD = 1_000_000 microusd`), atomic thread-safe reservation preventing concurrent oversell, idempotent reconciliation/refund/unknown-actual retention, gross vs credit-offset vs net spend separation, kill-switches, gateway bypass prevention, and automated Backend↔Edge SSOT parity tests.
4. **StoreKit 2 `.storekit` Local Test Fixture & Contract Proofs (`ios/Config/ReaderPod.storekit`, `StoreKitPricingContractTests.swift`, `test_revenuecat_entitlements_gate_d.py`)**: Validated zero hardcoded paywall prices or fake discounts, fail-closed trial eligibility, `$0` local `.storekit` v3 product parity (`app.readerpod.pro.annual`, `app.readerpod.pro.monthly`), and full RevenueCat webhook lifecycle coverage.

---

## 2. Backend (`backend/`) Outbound Callsite Audit

| Callsite (File & Symbol) | External Service / Endpoint | Registry `sku_id` | Path Type (Direct / Proxy / Fallback / Retry / Cancel) | Privacy Zone & Cache | Gate Status |
|---|---|---|---|---|---|
| `backend/apps/core/ai_gateway.py` (`CloudflareAIGatewayClient.chat_completions`, `vertex_generate_json`) | Cloudflare AI Gateway `/compat/chat/completions` & `/google-vertex-ai/...:generateContent` | `cloudflare_ai_gateway:gemini-2.5-flash`, `google_vertex_ai:gemini-3.8-flash` | CF AI Gateway BYOK / Unified Billing proxy; blocks unmocked pytest | Zone C sends `cf-skip-cache: true` via callers | `gated` |
| `backend/apps/ai_companion/service.py` (`CloudflareAIGatewayLLMProvider.generate`, `send_co_reader_message`) | Cloudflare AI Gateway `/compat` (Folio Q&A & summary) | `cloudflare_ai_gateway:gemini-2.5-flash` (+ `:output`) | Explicit user-triggered proxy; atomic pre-call `reserve_budget`, gateway URL check, idempotent refund on timeout/error, deterministic fallback when unconfigured | Zone C enforces `cf-skip-cache: true`; tenant-checked blocks | `fixed_in_this_pr` |
| `backend/apps/translation/service.py` (`OpenAIGatewayTranslationClient._request_json_translation`) | CF AI Gateway Vertex `gemini-3.8-flash` -> `/compat` `gemini-2.5-flash` fallback | `google_vertex_ai:gemini-3.8-flash`, `cloudflare_ai_gateway:gemini-2.5-flash` | Explicit user-triggered; calls `assert_billing_allowed` before gateway call; per-user quota ledger | Zone-scoped R2 cache key via `build_scoped_cache_key` (now fail-closed on empty `owner_user_id`) | `gated` |
| `backend/apps/audio/tts_providers.py` (`UnifiedTTSService.stream_fish_audio`, `synthesize_fish_audio`) | CF AI Gateway `custom-fish-audio/v1/tts` (`s3-pro-free`) | `fish_audio:s3-pro-free` | CF AI Gateway BYOK + `FISH_SHARED_CONCURRENCY_POOL` (5 slots, 2 reserved interactive) + bounded backoff retries (`max_retries=2`) + promo-expiry check (`2027-01-01T08:00:00Z`) | User/Zone scoped R2 audio cache | `gated` |
| `backend/apps/audio/tts_providers.py` (`UnifiedTTSService.stream_mimo_tts`, `synthesize_mimo_tts`) | CF AI Gateway `custom-xiaomi-mimo/v1/audio/speech` | `xiaomi_mimo:mimo-v2.6-tts` | Always blocked fail-closed (`BillingTier.UNKNOWN`, `unit_price_microusd=null`, `approval_status=unapproved`) | N/A (blocked) | `gated` |
| `backend/apps/audio/tts_providers.py` (`UnifiedTTSService.stream_edge_tts`, `synthesize_edge_tts`) | Microsoft Edge Neural TTS (`edge_tts`) | `edge_tts:neural` | Zero-unit-cost free fallback (`commercial_terms_verified=false`) | Cached in R2 | `read_only_free` |
| `backend/apps/audio/tts_providers.py` (`FishAudioSTTService.transcribe_bytes`, `transcribe_url`) | CF AI Gateway `custom-vercel-ai-gateway/v4/ai/transcription-model` -> opt-in `custom-fish-audio/v1/asr` | `vercel_ai_gateway:fish-audio/transcribe-2-pro`, `fish_audio:transcribe-2-pro` | Transcript-First gated; 60 MiB cap; promo-expiry check (`2027-01-01T08:00:00Z`); direct paid Fish requires `allow_paid_fallback=True` | Zone-scoped transcript cache | `gated` |
| `backend/apps/extraction/service.py` (`DirectHTTPFetcher.fetch`, `FxTwitterFetcher.fetch`) | Direct public publisher HTTP / `api.fxtwitter.com` | `direct_http:beautifulsoup`, `fxtwitter:public` | Free-first SSRF-checked direct fetch; domain blocklist short-circuits before fetch | Zone A / B / C per article | `read_only_free` |
| `backend/apps/extraction/service.py` (`ContentExtractionService._firecrawl_available`, `FirecrawlFetcher.fetch`) | Firecrawl Cloud scrape fallback | `firecrawl:cloud` | Disabled by default (`ALLOW_PAID_EXTRACTION_FALLBACK=true` required); unconditionally `False` in `context="discover"`; gated by `assert_billing_allowed` | Zone-scoped content store | `gated` |
| `backend/apps/extraction/transcripts.py` (`TranscriptResolver.resolve_with_status`) | Native RSS / YouTube captions -> optional STT | `vercel_ai_gateway:fish-audio/transcribe-2-pro` | Transcript-First waterfall; transient caption failure returns `PROVIDER_TEMPORARY_FAILURE` with 0 STT invocations | Zone-scoped | `gated` |
| `backend/apps/discovery/jev/client.py` (`JevDecisionClient`) | CF Workers AI `/ai/run` + AI Gateway (`typesafe/jev-1.14.0`) | `typesafe:jev-1.14.0` | Sole default Discover paid model; `$5.00/mo` hard DB ledger cap (`ProviderCallLedger`), single-flight locks, circuit breaker, 429 `Retry-After`, blocked in unmocked pytest | Zone A public metadata only (PII stripped) | `gated` |
| `backend/apps/discovery/embeddings.py` (`VertexEmbeddingClient`) | Legacy Vertex `gemini-embedding-001` | `google_vertex_ai:gemini-embedding-001` | Legacy/superseded by Discover V2 (ADR-0011); `disabled_by_default`, `unit_price_microusd=null` in registry; blocked by `assert_discover_provider_allowed` | Zone A only | `gated` |
| `backend/apps/discovery/reranker.py` (`capture_posthog_event`) | PostHog `us.i.posthog.com` | `posthog:events` | Best-effort non-blocking telemetry when `POSTHOG_PROJECT_TOKEN` set; no PII/private text | Aggregate metrics only | `gated` |
| `backend/apps/discovery/author_enrichment.py` (`FirecrawlCloudAuthorClient`) | CF AI Gateway BYOK `custom-firecrawl/v2/*` -> direct `api.firecrawl.dev/v2/*` fallback | `firecrawl:cloud` | Layer 2 fallback ONLY when Layer 1 free RSS/RSSHub yields `< 5` works or missing avatar; `search` capped at `limit <= 10` (2 credits); `fetched_page_urls` ledger prevents duplicate scrape credits | Zone A public author metadata | `gated` |
| `backend/apps/discovery/service.py`, `supply.py`, `management/commands/sync_discovery_supply.py` | Public RSS/Atom/JSON feeds (`httpx.get`) | `direct_http:beautifulsoup` | Free public feed polling, 4 MiB byte cap, 8s timeout cap, 15 entries/feed default | Zone A public catalog | `read_only_free` |
| `backend/apps/library/storage.py`, `audio/service.py`, `extended/service.py`, `sync/service.py` | Cloudflare R2 S3-compatible API (`boto3.client`) | `cloudflare:r2_class_a`, `cloudflare:r2_class_b`, `cloudflare:r2_storage` | Tenant-isolated prefixes (`public/` vs `private/<user_id>/`); zero egress; R2 ops metered in registry | Strict Zone A vs Zone B/C tenant check (`assert_can_read_article`) | `gated` |
| `backend/` Django ORM (`settings.py`) | PlanetScale PostgreSQL primary DB | `planetscale:postgres_storage` | Authoritative relational store; unit price explicitly `null` / `unknown_requires_readonly_billing_token` | Row-level `user_id` isolation | `gated` |

---

## 3. Cloudflare Edge Workers (`infra/workers/`) & Workflows (`infra/workflows/`) Audit

| Callsite (File & Handler) | External Service / Binding | Registry `sku_id` | Path Type (Direct / Proxy / Fallback / Retry / Cron / Queue) | Privacy Zone & Cache | Gate Status |
|---|---|---|---|---|---|
| `infra/workers/cost-budget-guard.ts` (`EdgeBudgetAdmissionGuard`, `assertDiscoverProviderAllowed`, `assertExplicitUserTriggerForAI`) | Edge SSOT admission & Discover `#11` guard | All shared SKUs | Fail-closed integer micro-USD reserve/reconcile, kill-switch, gateway URL check, retry storm cap, Zone C cache isolation | Zone A/C strict isolation | `fixed_in_this_pr` |
| `infra/workers/index.ts` (`callVertexGeminiDetailed`, `callVertexGeminiStreamResponse`, `openHedgedVertexGeminiStream`) | CF AI Gateway Vertex `gemini-3.8-flash` (`:generateContent` & `:streamGenerateContent`) | `google_vertex_ai:gemini-3.8-flash` (+ `:output`) | Explicit user-triggered Reader translation (`POST /v1/translations/blocks`, `/stream`) & Folio; bounded retry (`429`/`503`) and hedged SSE (max 3 attempts at 2.5s/5.5s only on stall) | R2 block cache (hit = 0 new inference); `cf-aig-skip-cache` on stream | `gated` |
| `infra/workers/folio-stream.ts` (`openVertexFolioStream`, `openHedgedVertexFolioStream`) | CF AI Gateway Vertex `gemini-3.8-flash` SSE + optional Google Search grounding | `google_vertex_ai:gemini-3.8-flash` (+ `:output`) | Explicit user-triggered Folio Q&A / Summary; max 3 hedged attempts; abort propagation cancels losing streams | Summary R2 cache hit = 0 inference; `cf-aig-skip-cache: true` | `gated` |
| `infra/workers/index.ts` (`synthesizeVercelFishTts`, `openAudioStreamWithFirstByteTimeout`) | CF AI Gateway `custom-fish-audio/v1/tts` & `custom-vercel-ai-gateway/v4/ai/speech-model` | `fish_audio:s3-pro-free`, `vercel_ai_gateway:fish-audio/s3-pro` | Explicit user TTS playback; bounded attempts; promo expiry `2027-01-01T08:00:00Z` tracked in SSOT | R2 audio cache hit = 0 synthesis | `gated` |
| `infra/workers/stt-proxy.ts` (`handleCachedSttTranscribe`) | `CONTENT_BUCKET` R2 cache -> `DJANGO_BACKEND` container STT | `vercel_ai_gateway:fish-audio/transcribe-2-pro`, `cloudflare:r2_class_b` | Explicit user-triggered STT proxy; R2 cache hit (`cache/stt/v2/<sha256>.json`) short-circuits with 0 upstream container/STT calls | R2 cache HIT returns immediately | `gated` |
| `infra/workers/extract.ts` (`handleWebExtract`) | Stage 1 Direct HTTP + Readability/Defuddle -> Stage 2a Firecrawl Local -> Stage 2b CF Browser Run -> Stage 3 Paid Cloud (`Exa`/`Firecrawl`/`Apify`) | `direct_http:beautifulsoup`, `fxtwitter:public`, `firecrawl:local`, `cloudflare:browser_run`, `firecrawl:cloud`, `exa:search`, `apify:actor` | Free-first waterfall; Stage 3 disabled by default (`ALLOW_PAID_EXTRACTION_FALLBACK=true` required) and unconditionally blocked in Discover; `api.firecrawl.dev` rejected in Stage 2a | R2 extract cache (`cache/extract/v1/`) | `gated` |
| `infra/workers/discover.ts` & `jev.ts` (`refreshDiscoverCatalog`, `callJevSystemOne`, `rerankCandidatesWithJev`) | Free RSS/HN/Apple Podcasts/XWorkMind feeds + CF Workers AI Binding `env.AI.run("typesafe/jev-1.14.0", ..., { gateway })` | `direct_http:beautifulsoup`, `typesafe:jev-1.14.0` | Daily 24h Cron (`0 5 * * *`); 420–700 candidate pool; Jev monthly R2 ledger cap (`$5.00/mo`); ZERO fallback to Gemini/OpenAI/Google Ranking API | Zone A public metadata only; forbidden PII keys rejected before call | `gated` |
| `infra/workers/discover-prewarm.ts` & `index.ts` (`/v1/ops/discover/prewarm`, `queue()`) | Legacy Discover prewarm tombstone | None (0 calls) | Permanently disabled (`DISCOVER_AI_PREWARM_ENABLED = false`): HTTP `410 Gone`, `enqueueDiscoverPrewarmUrls` no-op, `prewarmDiscoverArticle` no-op, `drainLegacyPrewarmMessages` acks without fetch | Preserves legitimate historical R2 cache | `gated` |
| `infra/workers/index.ts` (`handleDiscoverySearch`, `runExaWebSearch`) & `apify.ts` | `api.exa.ai/search`, `api.apify.com/v2/acts/*` | `exa:search`, `apify:actor` | Disabled by default (`DISCOVER_ALLOW_PAID_SEARCH="true"` required); returns `disabled_by_policy: true` with 0 outbound calls even when keys exist in env | No cache | `gated` |
| `infra/workers/classify.ts` (`classifyArticleTopics`) | CF AI Gateway `google-ai-studio/v1beta/decisions` (`gemini-decision-1`) | `google_ai_studio:gemini-decision-1` | Explicit auto-tag endpoint; R2 cached; pricing currently `null` (`unknown`) in SSOT — requires billing verification before broad rollout | R2 cache | `gated` |
| `infra/workers/author-firecrawl.ts`, `authors.ts`, `author-registry.ts`, `author-rsshub.ts` | Free native RSS/Wikipedia/FxTwitter/RssHubContainer -> Layer 2 Firecrawl v2 via CF AI Gateway BYOK | `direct_http:beautifulsoup`, `fxtwitter:public`, `firecrawl:cloud`, `typesafe:jev-1.14.0`, `cloudflare:container_memory` | Free Layer 1 first (0 credits if `>= 5` works + avatar); Firecrawl `markdown+links` 1 credit/page; `search` capped at `limit <= 10`; `fetchedPageUrls` dedup ledger; `RssHubContainer` `sleepAfter = "15s"` + explicit `stopRssHubContainer` after queue batch | Zone A public author registry in R2 + PG | `gated` |
| `infra/workers/publisher-brand.ts` | Free Brandfetch/Favicon/R2 cache -> optional Firecrawl brand scrape (`PUBLISHER_BRAND_FIRECRAWL_ENABLED`) | `firecrawl:cloud`, `cloudflare:r2_class_a`, `cloudflare:r2_class_b` | R2 cached with negative cooldown lock so failed domains do not burn repeated Firecrawl credits | Zone A public brand assets | `gated` |
| `infra/workers/index.ts` (`scheduled()`, `queue()`, `email()`) & `infra/workflows/rss-ingestion.ts` | Crons `*/15 * * * *` (RSS due poll + `:00`/`:30` non-AI synthetic canary) & `0 5 * * *` (daily Discover); `IMPORT_QUEUE`, `RSS_QUEUE`, `INGESTION_DLQ`; CF `EMAIL.send` | `cloudflare:queues_ops`, `cloudflare:workers_requests`, `cloudflare:workers_cpu` | Bounded queue batch size (`10`), `max_retries: 5` -> DLQ; ZERO background generative AI triggered in cron, queue, or inbound email | Tenant-scoped for user feeds/newsletters | `gated` |
| `infra/workers/canary.ts`, `voices.ts`, `ploy-proxy.ts`, `legal-pages.ts` | Synthetic extraction probes, Edge voices list, marketing proxy, static legal HTML | `direct_http:beautifulsoup`, `edge_tts:neural` | Zero paid AI calls; read-only health/catalog/marketing paths | Public Zone A | `read_only_free` |
| `infra/wrangler.jsonc` (`DjangoBackendContainer`, `RssHubContainer`) | Cloudflare Containers (max 3 Django, max 2 RSSHub) | `cloudflare:container_memory` | Scale-to-zero containers (`RssHubContainer.sleepAfter = "15s"`); zero permanent background AI agents | Standard container isolation | `gated` |

---

## 4. iOS App (`ios/Apps/ReaderPodApp/`), ShareExtension & `ReaderPodCore` Audit

| Callsite (File & Symbol) | Destination / SDK | Registry `sku_id` | Trigger & Implicit-AI Verification | Gate Status |
|---|---|---|---|---|
| `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ResilientHTTPClient.swift` & `ReaderPodAPIClient.swift` | ReaderPod Edge Gateway (`API_BASE_URL`) | `cloudflare:workers_requests` | Single resilient transport with timeouts, jittered `5xx`/`429` retry cap, per-host circuit breaker; zero bare `URLSession.shared` bypasses (enforced by `ios-architecture-guard.sh`) | `gated` |
| `ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift` (`translateBlocks*`) | `POST /v1/translations/blocks` & `/stream` | `google_vertex_ai:gemini-3.8-flash` | Explicit user tap on Translate toggle only; save/open/scroll/refresh/sync trigger 0 translation calls; guarded by PostHog kill-switch `bilingual_translation_enabled` | `gated` |
| `ios/Apps/ReaderPodApp/Features/Reader/FolioModels.swift` | `POST /v1/co-reader/co-reader/ask`, `/summary`, `/stream` | `google_vertex_ai:gemini-3.8-flash`, `cloudflare_ai_gateway:gemini-2.5-flash` | Explicit user tap on Folio Q&A/Summary only; guarded by PostHog kill-switch `ai_coreader_enabled` | `gated` |
| `ios/Apps/ReaderPodApp/Features/Audio/AudioPlayerController.swift` & `TTSVoiceCatalog.swift` & `CloudSTTClient.swift` | `POST /v1/reader-audio/audio/synthesize`, `/transcribe`, `GET /voices` | `edge_tts:neural`, `fish_audio:s3-pro-free`, `vercel_ai_gateway:fish-audio/transcribe-2-pro` | Explicit user tap on Listen / Transcribe only; static voice catalog & previews cached | `gated` |
| `ios/Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift` & `LiveWebArticleExtractor` & `RSSFeedFetcher` | `GET /v1/discover/feed`, `POST /v1/extract`, public RSS feeds, `POST /v1/classify` (auto-tags) | `direct_http:beautifulsoup`, `google_ai_studio:gemini-decision-1` | Save/open/scroll/refresh/sync trigger 0 generative translation/summary/TTS/STT calls | `gated` |
| `ios/Apps/ReaderPodApp/Services/LiveServicesManager.swift` & `SharedUI/ProPaywallView.swift` & `Features/Profile/ProfileSheetView.swift` | ClerkKit, RevenueCat SDK / StoreKit 2 (`app.readerpod.pro.annual`, `app.readerpod.pro.monthly`), PostHog SDK | `posthog:events` | Dynamic StoreKit localized pricing only (zero hardcoded `$`/fake discounts), fail-closed trial eligibility, reinstall `Transaction.currentEntitlements` + `syncPurchases()` repair | `fixed_in_this_pr` |
| `ios/Apps/ShareExtension/ShareViewController.swift` | Local App Group GRDB queue write ONLY | None ($0) | Zero direct network AI/extraction calls inside ShareExtension; queues URL locally for main app ingestion | `read_only_free` |

---

## 5. GitHub Actions CI (`/.github/workflows/`) Cost Audit

| Workflow | Runner(s) | Registry `sku_id` | Cost Controls | Gate Status |
|---|---|---|---|---|
| `.github/workflows/ios-ci.yml` | `ubuntu-latest` (5–10m) + `macos-26` (15–35m, 10x rate) | `github_actions:ubuntu_runner`, `github_actions:macos_runner` | Always-Reporting path-filter skips all `macos-26` jobs on docs-only & backend-only PRs; `cancel-in-progress: true`; SPM caches enabled | `gated` |
| `.github/workflows/backend-ci.yml` | `ubuntu-latest` (5–15m) | `github_actions:ubuntu_runner` | Always-Reporting path-filter skips Django/Postgres/Worker jobs on docs-only & iOS-only PRs | `gated` |
| `.github/workflows/deploy-cloudflare.yml` | `ubuntu-latest` (15–25m) | `github_actions:ubuntu_runner` | `main` branch push / manual dispatch only; serial concurrency; full Edge + Django pre-deploy gates | `gated` |
| `.github/workflows/synthetic-canary.yml` | `ubuntu-latest` (5m timeout, every 30 min) | `github_actions:ubuntu_runner` | Non-AI extraction & author health probes only; zero paid LLM/Firecrawl calls | `gated` |

---

## 6. Discover `#11` Hard Product Contract Verification

| Invariant | Enforcement Mechanism | Verification Proof |
|---|---|---|
| Daily 24h cadence (`0 5 * * *`) | `infra/wrangler.jsonc` + `infra/workers/index.ts` (`isDailyDiscoverRunDue`) | `infra/workers/__tests__/discover.test.mjs` |
| 420–700 daily raw candidate budget | `DISCOVER_DAILY_CANDIDATE_MIN=420`, `MAX=700` in `provider_pricing_registry.json`, `provider_governance.py`, `cost-budget-guard.ts` | `test_cost_governance_gate_d.py`, `cost-budget-gate-d.test.mjs` |
| TypeSafe Jev sole default paid model (budget-capped `$5.00/mo`) | `DISCOVER_ALLOWED_POLICY_KEYS`, `JevDecisionClient`, `jev.ts` R2 monthly cap | `test_provider_governance.py`, `test_cost_governance_gate_d.py`, `cost-budget-gate-d.test.mjs` |
| Zero background translation/summary/TTS/STT/embedding/paid-search | `discover-prewarm.ts` tombstone (HTTP 410 + no-op queue drain) + `assert_discover_provider_allowed` | Spy-injected proofs in `discover-prewarm.test.mjs`, `cost-budget-gate-d.test.mjs`, `test_cost_governance_gate_d.py` |
| Save/open/scroll/refresh/sync trigger 0 implicit AI calls | `assert_explicit_user_trigger_for_ai` / `assertExplicitUserTriggerForAI` | `test_cost_governance_gate_d.py`, `cost-budget-gate-d.test.mjs` |
| Authorized cache hit = 0 new inference | `cache_hit=True` short-circuit (`cache_hit_zero_bill`), R2 cache in `stt-proxy.ts`, `folio-stream.ts`, `index.ts` | `test_cost_governance_gate_d.py`, `cost-budget-gate-d.test.mjs` |
| Transcript-First / pass-through audio | `TranscriptResolver` returns `PROVIDER_TEMPORARY_FAILURE` without invoking STT | `test_provider_governance.py` |
| Zero permanent background AI agents/containers | `RssHubContainer.sleepAfter = "15s"` + explicit stop after batch | `infra/workers/rsshub-container.ts`, `infra/workers/__tests__/rsshub-container.test.mjs` |

---

## 7. StoreKit 2 Local Testing & Live Billing Limitations (Explicit Honesty)

1. **StoreKit 2 Testing Boundary (`$0` Real Charges)**:
   - `ios/Config/ReaderPod.storekit` defines valid Xcode StoreKit Configuration JSON v3 matching the exact production product IDs in `LiveServicesManager.swift` (`app.readerpod.pro.monthly`, `app.readerpod.pro.annual`) for local Xcode / `SKTestSession` and Sandbox verification without incurring real charges or changing production prices.
   - `ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/StoreKitPricingContractTests.swift` verifies `.storekit` JSON integrity, `ProPaywallView.swift` dynamic pricing (zero hardcoded `$` prices or fake discounts), fail-closed trial eligibility, and the complete StoreKit 2 / RevenueCat entitlement lifecycle state machine under Swift 6 + Thread Sanitizer (`macos-26` CI).
   - Interactive `SKTestSession` execution against Xcode's StoreKit test harness requires macOS + Xcode (`xcodebuild test` with `ReaderPod.storekit` attached to the scheme); on Linux dev VMs without Swift/Xcode, Swift runtime tests are verified by `ios-ci.yml` (`macos-26`) rather than claimed locally executed.
2. **Billing Alerts Are Advisory Only**:
   - Cloudflare Billing Notifications and GCP Budget Alerts are **delayed observability alerts**, NEVER hard spend caps. Hard fail-closed enforcement lives exclusively in `provider_governance.py` (`BudgetAdmissionController`), `cost-budget-guard.ts`, `jev.ts` / `jev/client.py`, and kill-switches (`READERPOD_COST_KILL_SWITCH` / PostHog feature flags).
3. **Unknown Live Billing Items**:
   - Live invoices and remaining credit balances (Cloudflare startup credits, GCP Vertex credits, PlanetScale Postgres tier/credits, Firecrawl credits, PostHog live volume, Xiaomi MiMo V2.6 pricing, `gemini-decision-1` pricing) require read-only billing tokens and remain explicitly marked `unknown_requires_readonly_billing_token` until audited with read-only credentials.
