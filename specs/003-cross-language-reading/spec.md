# Feature Specification: Cross-Language Discovery, Full Translation & Bilingual Reading

**Feature Branch**: `003-cross-language-reading`

**Created**: 2026-12-07

**Last Updated**: 2026-12-09

**Status**: Active — Updated with 2026-12-09 Discover Zero-Background-Translation Amendment (Issues `#1`, `#8`, `#11`, `#14`)

> **2026-12-09 Amendment (Binding — Supersedes Background/Default Discover Card Translation)**:
> - **Discover cards display original-language titles and original publisher descriptions only.** Automatic background translation of Discover titles, summaries, or full text — including Vertex/Gemini Batch API pre-translation — is **prohibited** (`#8`, `#11`, `#14`).
> - `UserLanguagePreference.translate_discover_cards` defaults to `false`. Saving, opening, refreshing, or syncing an article MUST NOT trigger translation API calls.
> - **User-initiated on-demand Reader translation** (Original / Full Translation / Paragraph-by-Paragraph Bilingual) with exact `locator_id` anchoring, terminology consistency, partial-failure retry, and permission-scoped R2 caching remains **100% intact**. Existing legitimate cached translations remain readable without deletion.

**Input**: Issue #1 Section P0.3 ("跨语言发现、全文翻译与双语阅读") and Constitution v1.1.0 Principles I, III, IV, V — Deliver a language-agnostic cross-language reading architecture (`en` -> `zh-Hans` primary launch pair) covering auto-detected source languages, translated Discover titles/summaries with one-tap original reveal and machine-translation disclosure, seamless Reader switching between **Original**, **Full Translation**, and **Paragraph-by-Paragraph Bilingual** modes preserving exact `locator_id` position and rich formatting, and on-demand segmented full-text translation with progressive display, partial-failure retry, terminology consistency, and permission-scoped R2 caching.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Language-Agnostic Preferences & Auto Source Detection (Priority: P1)

As a multilingual reader, I want ReaderPod to automatically detect each article's or transcript's source language and let me configure my preferred reading language and listening language (starting with `en` -> `zh-Hans` at launch, while supporting any standard BCP-47 language pair such as `ja`, `ko`, `es`, `fr`) so that cross-language assistance activates seamlessly only when content is in a language other than my preferred language.

**Why this priority**: Language-agnostic preferences and accurate BCP-47 language detection prevent hardcoding Chinese-only assumptions (Constitution Principle I) and avoid unnecessary translation API calls when source and target languages already match.

**Independent Test**: Set `preferred_read_lang` to `zh-Hans`, then switch to `ja` and `en`; verify English articles offer translation when `preferred_read_lang` is `zh-Hans` or `ja`, skip translation cleanly when `preferred_read_lang` is `en`, and verify no schemas, prompts, or API contracts hardcode `zh-Hans`.

**Acceptance Scenarios**:

1. **Given** an authenticated user configures `preferred_read_lang` and `preferred_audio_lang` using standard BCP-47 tags, **When** preferences are saved, **Then** they persist across iPhone and iPad and govern Discover card translation and Reader translation defaults.
2. **Given** an article or transcript whose `detected_language` already matches the user's `preferred_read_lang`, **When** opened in Discover or Reader, **Then** ReaderPod displays the original content directly without invoking translation APIs or showing machine-translation disclosure badges.

---

### User Story 2 - Cross-Language Discover Cards with One-Tap Original Reveal (Priority: P1)

As a reader browsing global English essays in Discover while preferring Simplified Chinese (or another target language), I want Discover card titles and summaries to appear in my preferred language with a clear source-language badge, machine-translation disclosure, and one-tap toggle to reveal the original title and summary so that I can judge editorial quality transparently before saving or reading.

**Why this priority**: Cross-language discovery lowers the barrier to global long-form reading while honoring Constitution Principle III's strict provenance and disclosure rules.

**Independent Test**: Browse `Discover` on iPhone and iPad with `preferred_read_lang = zh-Hans` and `translate_discover_cards = true`; verify English cards display translated titles and summaries alongside an explicit source-language + MT disclosure indicator, tap once to reveal the original English title/summary in place, and verify repeated requests hit the bounded Zone A card translation cache without redundant API billing.

**Acceptance Scenarios**:

1. **Given** a user with `preferred_read_lang = zh-Hans` browsing Discover cards whose `detected_language = en`, **When** cards are displayed, **Then** ReaderPod translates visible card titles and summaries on demand (bounded to requested cards, never pre-translating the entire catalog), caches results in Zone A, and renders a clear source-language badge and machine-translation disclosure.
2. **Given** a translated Discover card, **When** the user taps the original-language reveal control, **Then** the card toggles cleanly in place between the translated title/summary and the original title/summary without navigating away or losing scroll position.
3. **Given** the translation provider is temporarily unavailable or rate-limited while browsing Discover, **When** Discover loads, **Then** cards fall back gracefully to original titles and summaries without blocking Discover browsing or saving to `Queue`.

---

### User Story 3 - Seamless Original / Full Translation / Bilingual Reader with Exact `locator_id` Position (Priority: P1)

As a reader reading a long-form English article or transcript in ReaderPod, I want to switch seamlessly between **Original**, **Full Translation**, and **Paragraph-by-Paragraph Bilingual** view at any point in the article while preserving headings, links, quotes, code blocks, tables, formulas, images, captions, and my exact reading position (`locator_id`) so that I can read deeply without ever losing my place or having summaries substituted for the full text.

**Why this priority**: Faithful full-text and paragraph-by-paragraph bilingual reading with zero scroll drift is ReaderPod's signature reading experience (Constitution Principles I & III).

**Independent Test**: Open a real 3,000+ word English long-form article (containing headings, links, blockquotes, code blocks, inline images, and captions) on iPhone and iPad, scroll to a specific mid-article paragraph (`blk_v1_*`), switch Original -> Full Translation -> Bilingual -> Original, and verify exact `locator_id` restoration, preserved rich formatting (code blocks and formulas kept intact without corruption), and offline readability once cached.

**Acceptance Scenarios**:

1. **Given** a user is reading paragraph `blk_v1_0042_*` in Original mode, **When** they switch to **Full Translation** or **Paragraph-by-Paragraph Bilingual** mode (or back to **Original**), **Then** the Reader restores the viewport to the exact `blk_v1_0042_*` paragraph without scroll jumps or drift.
2. **Given** an article containing headings, hyperlinks, blockquotes, code blocks, tables, formulas, images, and captions, **When** rendered in Full Translation or Bilingual mode, **Then** every block maps 1:1 to its canonical `locator_id`, hyperlinks and structural formatting are preserved, code blocks/formulas pass through uncorrupted, and full text is translated faithfully (never replaced by a summary).
3. **Given** a previously translated article cached locally in `GRDB.swift`, **When** the device enters Airplane Mode, **Then** the user can still switch freely between Original, Full Translation, and Bilingual views offline.

---

### User Story 4 - On-Demand Segmented Full-Text Translation, Partial Retry & Permission-Scoped Cache (Priority: P2)

As a reader translating a long-form article, I want translation to execute on demand in ordered segments (prioritizing my current reading position) with progressive display, a clear progress indicator, cancel support, terminology consistency across segments, partial-failure retry without losing completed paragraphs, and strict permission-scoped caching so that long articles feel responsive, cost-disciplined, and private.

**Why this priority**: Long-form essays (5,000–15,000 words) cannot block on a single monolithic LLM call; segmented progressive translation with permission-scoped R2 caching controls latency, cost, and Zone A/C tenant isolation (Constitution Principles IV & V).

**Independent Test**: Trigger translation on a long English article via `POST /v1/translations/articles/{article_id}`; verify first segments stream/appear before later segments finish, simulate a provider failure on segment 3 of 8 and verify segments 1–2 and 4–8 remain preserved while retrying only segment 3 succeeds, verify repeated reads of the same `(article_version, target_lang)` hit permission-scoped R2 cache with 0 provider API calls, and verify User B cannot read User A's Zone C private article translation cache.

**Acceptance Scenarios**:

1. **Given** a user requests Full Translation or Bilingual mode on an uncached long-form article, **When** the segmented translation job starts, **Then** the backend prioritizes segments starting at `priority_locator_id`, streams/persists completed segments progressively, displays a non-blocking progress indicator, and allows the user to cancel remaining segments.
2. **Given** one or more segments fail due to provider timeout, rate limit, or malformed output, **When** the job settles in `partial_failed` state, **Then** all completed segments remain visible and cached, failed segments display an inline retry affordance (falling back to original text in place), and tapping retry re-translates only the failed segments.
3. **Given** an article with recurring domain terms or proper nouns, **When** translated across multiple segments, **Then** an extracted per-article terminology glossary is passed to subsequent segments to maintain consistent translations.
4. **Given** a Zone C private/paywalled article translated by User A, **When** User B requests translation for the same URL or article ID, **Then** User A's Zone C R2 translation cache is strictly inaccessible to User B; only authorized Zone A public articles may share a Zone A translation cache.

---

### Edge Cases

- **No Unbounded Pre-Translation**: The system MUST NOT batch-translate the entire web or entire Discover catalog in the background; translations run strictly on demand (visible Discover cards or user-opened articles) with per-user quota controls.
- **Provider Timeout / Rate Limit / Quota Exhaustion**: If Cloudflare AI Gateway returns 429/5xx or the user exceeds their quota, the Reader surfaces a clear non-blocking status banner, preserves Original text readability, and offers retry or fallback provider routing via Cloudflare AI Gateway.
- **Malformed or Untranslated LLM Output**: Output validator checks block count parity, exact `locator_id` alignment, non-empty text, and target-language script sanity; malformed segment responses are rejected and retried rather than cached or rendered as garbled output.
- **Code Blocks, Formulas & Inline URLs**: `code` and `formula` blocks default to passthrough (`is_passthrough = true`) so syntax is never mangled, while surrounding prose and image captions are translated cleanly.
- **Content Version Invalidation**: When a `CanonicalArticle` is re-extracted (`content_version` increments), cache keys include `content_version` so stale translations are never mismatched against new `locator_id` blocks.
- **Transcript Translation**: Video/podcast `TranscriptDocument` segments (`trn_v1_*`) follow the exact same segmented translation contract and `locator_id` alignment, keeping `audio_language`, `transcript_language`, and `target_lang` distinct.

## Clarifications

### Session 2026-12-07 (Constitution v1.1.0 & ADRs 0001–0005 Alignment)

- **Q1: How should LLM translation calls be routed and abstracted?**
  - **Resolved**: Per ADR 0004, all translation LLM calls MUST route through **Cloudflare AI Gateway (`/compat/chat/completions`)** using the official `openai` Python SDK behind a narrow `TranslationProvider` interface (no LiteLLM proxy/library, no Vercel AI Gateway), with explicit timeout, retry, cancellation, fallback, token/cost logging, and per-user quota controls.
- **Q2: Where are translated full-text artifacts cached?**
  - **Resolved**: In **Cloudflare R2** using strict permission-scoped prefixes (`public-translations/<article_id>/v<content_version>/<target_lang>/...` for Zone A authorized public articles; `private/<user_id>/translations/<article_id>/v<content_version>/<target_lang>/...` for Zone C private/paywalled articles), mirrored locally in `GRDB.swift` on iOS/iPadOS for offline reading.
- **Q3: Can third-party reference translation tools (e.g., Read Frog) be copied into ReaderPod?**
  - **Resolved**: Per Constitution Principle VI, any reference implementation requires mandatory license compatibility review before reuse; ReaderPod implements its own clean-room `TranslationProvider` and SwiftUI bilingual renderer with zero copyleft copying.

## Requirements *(mandatory)*

**Private translation boundary ([#336](https://github.com/alexj11324/readerPod/issues/336))**: Authorized public Zone A articles retain shared R2 block/article translation caching and isolate-level single-flight deduplication (`#8`). Requests marked `visibility_zone: "private"` (or non-`"public"`, `cache_bypass: true`, or `X-ReaderPod-Visibility-Zone: private`) MUST bypass shared Zone A R2 reads/writes and cross-request single-flight coalescing (`Cache-Control: private, no-store`, `X-ReaderPod-Cache: BYPASS`). Durable owner-linked private translations persist strictly under owner-scoped PostgreSQL (`owner_user_id`) and R2 (`private/<user_id>/translations/...`) storage. Full-text Worker and Django translation calls send `cf-aig-collect-log-payload: false` and `cf-aig-skip-cache: true` to Cloudflare AI Gateway; these headers do NOT certify downstream model-provider zero retention, historical log cleanup, or account-erasure completion.

### Functional Requirements

- **FR-001 (Language-Agnostic Preferences & Auto-Detection)**: System MUST store `preferred_read_lang`, `preferred_audio_lang`, `default_reader_mode` (`original|full_translation|bilingual`), and `translate_discover_cards` using standard BCP-47 tags (`en` -> `zh-Hans` launch pair; no Chinese-only hardcoding) and auto-detect source language per article/transcript.
- **FR-002 (On-Demand Discover Card Translation & Disclosure)**: System MUST translate requested Zone A Discover card titles and summaries on demand when `detected_language != preferred_read_lang`, cache results in Zone A keyed by `(catalog_item_id, content_version, target_lang)`, display source-language + machine-translation disclosure, and provide one-tap in-place original reveal.
- **FR-003 (Three Reader Display Modes)**: Native iPhone and iPad Reader MUST provide instant switching between **Original**, **Full Translation**, and **Paragraph-by-Paragraph Bilingual** views for both `ContentBlock` articles and `TranscriptDocument` transcripts.
- **FR-004 (Exact `locator_id` Position Preservation)**: Switching between Original, Full Translation, and Bilingual views (or changing typography/theme) MUST anchor and restore the exact `locator_id` (`blk_v1_*` or `trn_v1_*`) currently at the reading focus with zero drift.
- **FR-005 (Faithful Rich-Structure Preservation)**: Full-text translation MUST translate every eligible semantic block 1:1 by `locator_id`, preserving headings, links, quotes, lists, tables, images, and captions while passing `code` and `formula` blocks through uncorrupted. Summaries MUST NEVER substitute for full-text translation.
- **FR-006 (On-Demand Segmented Progressive Translation)**: Backend MUST partition articles into bounded token-budget segments, prioritize segments around `priority_locator_id`, persist and serve completed segments progressively, maintain a per-article terminology glossary across segments, and support user cancellation.
- **FR-007 (Output Validation & Partial-Failure Retry)**: System MUST validate every translated segment for exact `locator_id` parity and non-empty target output; failed segments MUST leave completed segments intact and support targeted retry (`retry_failed_only = true`) while showing original text in place.
- **FR-008 (Permission-Scoped R2 Caching & Versioning)**: Translated artifacts MUST be cached in Cloudflare R2 keyed by `(article_id, content_version, target_lang, prompt_version)` with strict Zone A vs. Zone C (`private/<user_id>/...`) prefix isolation; zero cross-tenant cache reads are permitted.
- **FR-009 (No Unbounded Pre-Translation & Cost/Quota Governance)**: System MUST NOT pre-translate unrequested articles; every translation call MUST route through Cloudflare AI Gateway (`/compat`) via the `openai` Python SDK with timeout, retry, fallback, token/cost logging, and per-user quota checks.
- **FR-010 (Offline Bilingual & Translated Reading)**: Once translated segments are fetched to the device, `GRDB.swift` MUST cache them locally so Original, Full Translation, and Bilingual views remain fully usable in Airplane Mode.
- **FR-011 (Accessibility & Native Craft)**: Bilingual and translated views MUST support Dynamic Type, VoiceOver (setting accurate `accessibilityLanguage` per original vs. translated paragraph so screen readers switch voices cleanly), Dark/Light/Sepia/Pure-Black themes, and Reduce Motion.
- **FR-012 (Observable Baselines)**: System MUST record first-segment translation latency, full-article translation latency, cache hit rate, token usage, and per-article cost telemetry via PostHog / Django logs.

### Key Entities

- **LanguagePreferences**: Per-user reading/audio language settings (`user_id`, `preferred_read_lang`, `preferred_audio_lang`, `default_reader_mode`, `translate_discover_cards`).
- **DiscoverCardTranslation**: Zone A bounded cache for Discover card metadata (`catalog_item_id`, `content_version`, `source_lang`, `target_lang`, `translated_title`, `translated_summary`, `disclosure_label`, `provider_model`).
- **ArticleTranslationCache**: Permission-scoped R2 metadata index (`id`, `article_id`, `content_version`, `source_lang`, `target_lang`, `visibility_zone`, `owner_user_id`, `prompt_version`, `r2_translation_key`, `glossary_json`, `status`, `completed_segments`, `total_segments`).
- **TranslationJob**: Idempotent async/progressive translation execution record (`id`, `idempotency_key`, `user_id`, `article_id`, `content_version`, `target_lang`, `priority_locator_id`, `status`, `first_segment_latency_ms`, `input_tokens`, `output_tokens`, `estimated_cost_microusd`, `error_category`).
- **TranslatedBlock**: R2 JSON unit aligned 1:1 with `ContentBlock.locator_id` / `TranscriptSegment.locator_id` (`locator_id`, `segment_index`, `status`, `translated_text`, `translated_rich_spans`, `is_passthrough`).
- **TranslationQuotaLedger**: Per-user daily/monthly token & cost usage record enforcing fair-use/entitlement quotas.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Zero-Drift `locator_id` Preservation)**: On real English long-form articles (3,000+ words) across iPhone and iPad, 100% of mode switches (Original <-> Full Translation <-> Bilingual) restore the exact `locator_id` block at the reading viewport without jumping to top or drifting paragraphs.
- **SC-002 (Faithful Formatting & Terminology)**: On a fixed regression set of real English long-form articles containing headings, links, quotes, code blocks, tables, and images, 100% of `locator_id` blocks align 1:1 with original blocks, 0 code blocks or URLs are corrupted, and 0 summaries substitute for full text.
- **SC-003 (Permission-Scoped Cache Hit & Isolation)**: Repeated reads of the same `(article_id, content_version, target_lang)` achieve 100% cache hit rate (0 redundant provider API calls), and isolation tests confirm 0 cross-user reads of Zone C private/paywalled translation caches.
- **SC-004 (Partial Failure Resilience)**: Injecting a simulated provider failure on an intermediate segment preserves 100% of completed segments, allows seamless reading of original text for the failed segment, and completes cleanly on `retry_failed_only` without re-billing completed segments.
- **SC-005 (Observable Latency & Cost Baselines)**: First-segment latency (p50/p95), full-article latency, token consumption, and per-article translation cost (in USD) are measured and recorded on real English long-form articles before locking production SLAs.
- **SC-006 (Discover Transparency & Offline Continuity)**: 100% of translated Discover cards display MT disclosure + source language and toggle to original text in one tap; 100% of locally cached translated articles remain readable in Original, Full Translation, and Bilingual modes in Airplane Mode.

## Assumptions

- Canonical `ContentBlock` (`blk_v1_*`) and `TranscriptSegment` (`trn_v1_*`) structures are established by `001-article-import-and-library`.
- `DiscoverCard` rendering and caching are established by `002-discover-and-cold-start`, which exposes optional `translated_title`, `translated_summary`, and `translation_disclosure` fields consumed here.
- Original & Translated TTS (`004-native-reader-audio-and-locator`) will reuse the `ArticleTranslationCache` and `TranslatedBlock` (`locator_id`) artifacts produced by this feature without re-translating.
- Default pre-translation of the entire web and public redistribution of unauthorized translations of copyrighted/paywalled works remain strictly out of scope.
