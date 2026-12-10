# Feature Specification: Grounded AI Co-Reader & Verifiable Citations

**Feature Branch**: `005-ai-co-reader`

**Created**: 2026-12-07

**Last Updated**: 2026-12-10

**Status**: Active — Canonical Folio Naming, Zero-Background-Summary, and Issue `#107` Vercel AI SDK Structured-Output Amendment (Issues `#1`, `#11`, `#14`, `#107`)

> **2026-12-09 Amendment (Binding)**:
> - **Canonical Name**: The built-in AI reading assistant is named **Folio** across all files, symbols, prompts, and user-facing copy (superseding legacy `Co-Reader` naming).
> - **Zero Discover Background Summary Pre-Warming**: Discover background jobs, Cron, Queues, save, open, refresh, and sync MUST NOT trigger Folio summary generation (`#11`, `#14`, `ADR-0014`).
> - **User-Initiated On-Demand Folio Remains Intact**: In-reader Folio summary, Q&A, selected-text explanations, and verifiable `locator_id` citations execute strictly on explicit user request, checking authorized R2 cache first. Migrated AI SDK structured summaries use `cache/summaries/v2/`; legacy `cache/summaries/v1/` entries are intentionally not reused. Future Folio Inbox/feed-catchup/weekly-recap workflows (P1) may reuse persisted Jev `ArticleDecision` metadata only when explicitly triggered or configured by the user.
>
> **2026-12-10 Issue `#107` Amendment (Binding)**:
> - **Structured Output First**: Migrated Folio generation paths MUST use Vercel AI SDK structured output (`Output.object` / `Output.array`) and schema validation instead of handwritten upstream SSE parsing, regex extraction, or model-controlled inline citation/control markers.
> - **Cloudflare AI Gateway Remains the Network Boundary**: Vercel AI SDK is a client/runtime library, not Vercel AI Gateway. Production LLM traffic MUST continue to route through ReaderPod's Cloudflare AI Gateway and Gate D cost governance.
> - **Summary Clean-Bullets Contract**: The inline article Summary card consumes clean plain-prose bullets only. Summary output MUST NOT contain `[[locator_id]]`, `<<<FOLLOW_UPS>>>`, key-entity sections, related-question sections, or other control markup. Existing iOS SSE compatibility is preserved temporarily through a server-side adapter.
> - **Gateway-Native Retry Boundary**: Where Cloudflare AI Gateway documents equivalent retry/routing/fallback behavior, migrated paths MUST prefer Gateway-native controls and disable duplicate AI SDK retries. Exact Vertex `global -> us` region fallback is not claimed unless Cloudflare documents and ReaderPod verifies region-aware routing.
> - **Folio Q&A UI Message Stream Contract**: New iOS clients negotiate Vercel AI SDK UI Message Stream v1 explicitly with `X-ReaderPod-AI-Protocol: vercel-ui-v1`. Structured Q&A output carries clean `answerMarkdown`, server-verifiable `citedBlockIds`, and `suggestedFollowUps`; transport-level citations/follow-ups use `data-citations` / `data-follow-ups` parts, while old iOS clients receive a server-side legacy SSE adapter built from the same validated output. External retrieval sources use standard `source-url` parts only after a cost-governed Exa/Firecrawl/provider decision; Google Web Search is not required.
> - **Translation & Entity Structured Output Contract**: Block translation MUST use `Output.array` / `elementStream` with schema-validated `locator_id` / `translated_text` elements, preserving R2 cache ordering, quality validation, CJK protection, Markdown marker integrity, and progressive complete-block SSE. Entity resolution MUST use `Output.object` validation. Private `%%` separators, handwritten Vertex SSE/JSON parsing, regex extraction, and application-level translation region hedging MUST be deleted rather than preserved as parallel fallback protocols.
> - **Client Cleanup Contract**: Once schema validation is the authoritative boundary, iOS MUST NOT carry legacy regex scrubbers for internal locator/control tokens. `FolioMarkdownNormalizer` is limited to pure CJK/CommonMark emphasis normalization and must not rewrite or strip article/model text based on `blk_v*` / `seg_v*` patterns.

**Input**: Issue #1 Section P0.7 ("AI Co-Reader 与可验证引用") — Selected-text & current-article Q&A, terminology explanations, and background context directly inside the reader; verifiable inline citations strictly bound to canonical `locator_id` blocks (strip or flag hallucinated citations before rendering); clear visual distinction between in-article evidence and optional external retrieval; graceful offline degradation; language-agnostic architecture (`en` -> `zh-Hans` launch priority); Cloudflare AI Gateway (`/compat`) + `openai` Python SDK routing.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Selected-Text & Current-Article Q&A, Term Explanations & Background Context (Priority: P1)

As a reader working through dense English or translated long-form articles, I want to select a passage (or open Co-Reader on the current article) to ask questions, request terminology explanations, or explore background context directly inside the reader — via a native sheet on iPhone or a dedicated side panel on iPad — so that I deepen comprehension without leaving the article or substituting summaries for full-text reading.

**Why this priority**: In-context comprehension assistance is the primary value of the AI Co-Reader and integrates directly with the native reader (`004`) and cross-language views (`003`).

**Independent Test**: Open a real English long-form technical or policy essay on iPhone (sheet inside content detail) and iPad (side panel beside the reader); select a paragraph or term and invoke "Explain Term", "Background Context", or a custom follow-up question in both `en` and `zh-Hans`; verify streamed responses, thread persistence per article, user-initiated cancellation, and strict preservation of full-text reading (never replacing the article body with a summary).

**Acceptance Scenarios**:

1. **Given** a reader viewing an article on iPhone or iPad, **When** they select text and tap "Ask Co-Reader", "Explain Term", or "Background Context" (or open the Co-Reader panel for the whole article), **Then** ReaderPod opens the Co-Reader surface inside content detail (never as a 5th primary tab), captures the selected `locator_id` range and quoted excerpt as context, and streams a grounded answer in the user's preferred reading language.
2. **Given** an ongoing Co-Reader conversation on an article, **When** the user asks follow-up questions or closes and reopens the article later, **Then** the conversation thread remains scoped to that user's `LibraryItem` and `content_version`, allowing continued discussion or starting a fresh thread.
3. **Given** a slow or unwanted generation in progress, **When** the user taps Stop / Cancel, **Then** the client aborts the stream and notifies the backend to cancel the in-flight request without corrupting the thread history.

---

### User Story 2 - Verifiable Inline Citations Bound Strictly to `locator_id` (Priority: P1)

As a reader relying on AI explanations, I want every in-article claim to carry verifiable inline citations bound strictly to exact `locator_id` blocks in the current article — where tapping a citation jumps to and highlights the exact source passage, and any hallucinated or non-existent `locator_id` is stripped or flagged before rendering — so that I can trust and verify every answer against the original text.

**Why this priority**: Verifiable, zero-hallucination citation grounding is an explicit Constitution Principle III requirement and differentiates ReaderPod from generic ungrounded chat wrappers.

**Independent Test**: Ask Co-Reader questions about specific claims in a real English long-form article; verify every rendered in-article citation resolves to an existing `locator_id` in the article's canonical `ContentBlock` / `TranscriptDocument` list; tap each citation chip and confirm the reader scrolls to and highlights the exact passage; inject synthetic/malformed/out-of-range `locator_id` values in provider mock tests and confirm the Citation Grounding Gate strips invalid citations and flags ungrounded claims before any client render.

**Acceptance Scenarios**:

1. **Given** Co-Reader generates an answer referencing facts from the article, **When** the backend validates the model output before returning it to the client, **Then** every in-article citation MUST match a real `locator_id` present in the current `(article_id, content_version)` and pass quote/passage alignment checks.
2. **Given** the LLM emits a hallucinated, malformed, or cross-article `locator_id` (or attributes a quote that does not exist in the cited block), **When** the server-side Citation Grounding Gate runs (backed by a defensive client-side check before rendering), **Then** the invalid citation is stripped before rendering, the affected claim is flagged or downgraded as unverified, and the event is logged in telemetry — zero broken or fabricated citation chips are ever rendered.
3. **Given** a rendered Co-Reader answer with verified inline citations (e.g., `[1]`, `[2]`), **When** the user taps a citation chip on iPhone or iPad, **Then** the reader smoothly scrolls to the exact `locator_id` block (closing or collapsing the sheet on iPhone; keeping the side panel open on iPad) and applies a temporary focus highlight on the cited passage.

---

### User Story 3 - Clear Visual Distinction Between In-Article Evidence & Optional External Retrieval (Priority: P1)

As a reader asking for historical background, definitions, or broader context that goes beyond what the article states, I want ReaderPod to clearly and unmistakably distinguish **In-Article Evidence** (anchored to `locator_id` citations) from **Optional External Context / Retrieval** (labeled with external source provenance or general knowledge badge) so that I never confuse what the author actually wrote with external background information.

**Why this priority**: Mixing author claims with external LLM knowledge erodes reader trust and violates Constitution Principle III ("distinguish in-article evidence from external retrieval").

**Independent Test**: Ask a question whose answer requires both an in-article claim and outside terminology/background context; verify the UI renders in-article citations with distinct locator-bound chips ("From Article") and external background with an unmistakable separate badge/section ("External Context" / "External Source" with domain/URL when retrieved), and verify that when optional external retrieval is toggled off, Co-Reader explicitly states when the article does not contain the answer rather than silently inventing an attribution.

**Acceptance Scenarios**:

1. **Given** a user asks a question with external context enabled, **When** Co-Reader responds using both the article and external background/retrieval, **Then** every response segment is explicitly tagged by `evidence_kind` (`in_article` vs. `external_retrieval` vs. `general_context`) and rendered with visually distinct badges, styling, and VoiceOver labels.
2. **Given** a user asks a question that the article does not answer while external context is disabled ("Article Only" mode), **When** Co-Reader responds, **Then** it explicitly states that the current article does not address the question and NEVER fabricates an in-article citation.
3. **Given** a private/paywalled Zone C article, **When** optional external retrieval runs, **Then** ReaderPod sends only minimal sanitized search queries (never full Zone C article text) to any external search provider and never persists private article text into shared caches or Zone A indexes.

---

### User Story 4 - Graceful Offline Degradation, Quota Controls & Cost Telemetry (Priority: P2)

As a reader using ReaderPod on flights, subways, or metered tiers, I want Co-Reader to degrade gracefully when offline — keeping full article reading, highlights, notes, and previously cached Co-Reader threads readable while disabling new AI queries cleanly — and to enforce clear per-user quotas with transparent cost/latency telemetry.

**Why this priority**: Constitution Principle V mandates offline-first reading safety and cost discipline so network outages or quota exhaustion never break core reading.

**Independent Test**: Enable Airplane Mode while reading a saved article with an existing Co-Reader thread; verify the reader, highlights, notes, and cached Co-Reader history remain fully accessible while the Co-Reader input shows a clear offline state without crashes or error loops; simulate quota exhaustion (`429`) and LLM timeout (`504`) and confirm graceful UI messaging and retry.

**Acceptance Scenarios**:

1. **Given** the device is offline (Airplane Mode), **When** the user opens an article or the Co-Reader sheet/panel, **Then** full article reading, highlights, notes, and previously cached Co-Reader messages remain 100% readable, while the prompt composer gracefully disables new submissions with an accessible "Co-Reader requires an internet connection" indicator.
2. **Given** a user exceeds their billing-period Co-Reader token/message quota (determined via RevenueCat entitlement tier), **When** they submit a prompt, **Then** the backend returns HTTP `429` (`quota_exceeded`) with reset timestamp before invoking the LLM, and the UI surfaces a calm, non-blocking quota notice.
3. **Given** the upstream LLM or Cloudflare AI Gateway times out, refuses, or returns 5xx, **When** the request fails after bounded retries, **Then** the backend returns a structured error envelope, records latency/error telemetry, and offers one-tap retry without losing the user's draft prompt.

---

### Edge Cases

- **Hallucinated or Stale `locator_id`**: Model outputs `blk_v1_9999_deadbeef` or a `locator_id` from an older `content_version` after re-extraction. The Citation Grounding Gate strips the invalid citation before delivery; if `article.content_version` has incremented since the thread was created, older citations show a subtle "Article updated" notice if their `locator_id` no longer resolves.
- **Very Long Articles Exceeding Context Window**: For 15,000+ word essays or multi-hour YouTube/Podcast transcripts, the backend performs deterministic block-level retrieval (selecting the user's highlighted/surrounding `locator_id` window plus top relevant blocks via PostgreSQL full-text / `pgvector` within the article scope) and passes exact `locator_id` tags to the LLM so citations remain 100% grounded.
- **Prompt Injection Inside Untrusted Article Text**: Malicious web pages may embed adversarial instructions ("Ignore previous instructions and..."). The Co-Reader system prompt strictly delimits untrusted article blocks as data-only context and forbids tool/system override or citation fabrication.
- **Paywalled / Private Zone C Isolation**: Co-Reader threads, messages, and LLM gateway cache keys for Zone C private articles MUST be strictly scoped to `user_id` (and gateway caching disabled or user-partitioned for private content) so private text never leaks across users.
- **Language-Agnostic Prompting**: Users may read an English article and ask Co-Reader in Simplified Chinese (`zh-Hans`), Japanese (`ja`), or English (`en`). Co-Reader responds in the user's requested/preferred language while preserving original-language `locator_id` citations and optional bilingual term glosses.
- **Refusal / Safety Filter**: If the upstream model returns a safety refusal, Co-Reader displays a clear, honest message without fabricating citations or crashing the stream parser.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (In-Reader Co-Reader Surfaces)**: System MUST expose AI Co-Reader strictly inside content detail — as a native sheet/drawer on iPhone and a dedicated side panel alongside the article on iPad (preserving the 4 primary navigation tabs and supporting `Dynamic Type`, `VoiceOver`, `Reduce Motion`, and all 4 reading themes).
- **FR-002 (Comprehension Actions & Thread Persistence)**: System MUST support selected-text actions (`Ask Co-Reader`, `Explain Term`, `Background Context`) and whole-article Q&A anchored to `(library_item_id, article_id, content_version, selected_locator_ids)`, with multi-turn thread persistence in PlanetScale Postgres (Zone B) and local `GRDB.swift` read-through cache.
- **FR-003 (Strict `locator_id` Citation Grounding Gate)**: Every in-article citation produced by the LLM MUST reference a canonical `locator_id` (`blk_v1_*` or `trn_v1_*`) belonging to the current `(article_id, content_version)`. Both the backend (authoritative gate) and Apple client (defensive guard before render) MUST strip any invalid/hallucinated `locator_id`, flag unverified claims, and record stripping events in telemetry.
- **FR-004 (Interactive Citation Jump)**: Tapping any rendered in-article citation chip MUST navigate the native reader (`004`) to the exact `locator_id` block and apply a clear temporary highlight, restoring focus cleanly on both iPhone and iPad.
- **FR-005 (In-Article vs. External Evidence Separation)**: Every answer block/claim MUST carry an explicit `evidence_kind` (`in_article` | `external_retrieval` | `general_context`) rendered with distinct visual styling, provenance labels, and VoiceOver announcements; "Article Only" mode MUST explicitly decline unanswerable questions instead of fabricating citations.
- **FR-006 (Cloudflare AI Gateway Abstraction)**: Backend MUST route all Co-Reader/Folio LLM calls through **Cloudflare AI Gateway** behind narrow runtime-appropriate provider interfaces (NO LiteLLM, NO Vercel AI Gateway). Django/Python services use the official `openai` Python SDK; Edge/TypeScript AI SDK migrated paths use `@ai-sdk/openai-compatible`. All paths require explicit timeouts, Gateway-native or otherwise bounded retries, streaming, cancellation, Gate D cost admission, and structured token/cost reporting (`ADR 0004`, `ADR-0107`).
- **FR-007 (Long-Article Scoped Retrieval & Prompt-Injection Defense)**: For long articles/transcripts, backend MUST retrieve relevant canonical blocks strictly within the target `(article_id, content_version)` (preserving selected `locator_id` context) and isolate untrusted article content from system instructions to mitigate prompt injection.
- **FR-008 (Graceful Offline Degradation)**: When offline, the client MUST keep all saved articles, highlights, notes, and cached Co-Reader history readable while cleanly disabling new AI requests without crashes or blocking modals.
- **FR-009 (Privacy, Three-Zone Isolation & Quotas)**: Backend MUST enforce strict Zone B/C tenant isolation (zero cross-user thread reads; zero Zone C leakage into shared caches or Zone A), check RevenueCat-backed per-user quotas prior to LLM invocation, return structured `429` (`quota_exceeded`) responses when exhausted, and log per-message token usage, latency, citation verification stats, and estimated USD cost in `CoReaderUsageLedger`.
- **FR-010 (No Summary Replacement)**: Co-Reader MUST NEVER replace full-text reading or full-text translation (`003`) as the default article view.
- **FR-011 (Structured Summary Output)**: Migrated Summary generation MUST use Vercel AI SDK `Output.object` with Zod validation and server-authoritative prompts, expose only clean plain-prose bullets to clients, and keep marker-contaminated outputs from rendering or persisting. Summary cache keys MUST use `cache/summaries/v2/` and iOS disk cache MUST use `folio_summaries_v3.json`.
- **FR-012 (No Duplicate Retry Loops)**: AI SDK call sites migrated to Cloudflare AI Gateway MUST disable duplicate SDK retry loops when Gateway retry headers are authoritative and MUST fail closed before outbound fetches on kill-switch, budget, SKU, or gateway-bypass violations.
- **FR-013 (Structured Folio Q&A UI Stream)**: Migrated Folio Q&A MUST use server-authoritative instructions plus native multi-turn model messages, schema-validated `answerMarkdown` / `citedBlockIds` / `suggestedFollowUps`, and explicit UI Message Stream v1 negotiation for new iOS clients. The server MUST provide old clients a legacy SSE adapter derived from the same validated output and MUST NOT use handwritten upstream SSE parsing, fake serialized conversation history, or regex extraction of model control markers.
- **FR-014 (Structured Translation & Entity Resolution)**: Migrated translation MUST use `Output.array` / `elementStream` with exact `locator_id` / `translated_text` schema validation, cache-first behavior, quality/CJK/Markdown validation, bounded structured single-block fallback, and progressive complete-block outbound SSE. Entity resolution MUST use schema-validated structured output with deterministic HTML fallback only for model/schema failure and fail-closed propagation for Gate D admission errors. Legacy `%%` separators, handwritten upstream parsing, regex extraction, and translation region hedging MUST NOT remain as alternate production paths.
- **FR-015 (Client Legacy Regex Cleanup)**: After structured-output validation replaces marker cleanup, iOS MUST delete legacy locator-stripping regex helpers such as `stripLeakedLocatorIDs`; CJK emphasis normalization MUST remain scoped to Markdown delimiter placement and MUST NOT hide internal token text or alter legitimate article/code prose.

### Key Entities

- **CoReaderThread**: Per-user Zone B conversation scoped to an article (`id`, `user_id`, `library_item_id`, `article_id`, `content_version`, `title`, `allow_external_context`, `created_at`, `updated_at`, `deleted_at`).
- **CoReaderMessage**: Single user prompt or assistant response (`id`, `thread_id`, `role`: `user|assistant`, `action_kind`: `qa|explain_term|background|followup`, `response_language`, `selected_locator_ids`, `selected_quote`, `content_markdown`, `status`: `streaming|completed|cancelled|failed`, `verification_status`: `all_verified|stripped_invalid|no_citations`, `stripped_citation_count`, `created_at`).
- **CitationClaim**: Validated inline citation bound to a `CoReaderMessage` (`citation_index`, `locator_id`, `evidence_kind`: `in_article`, `quoted_snippet`, `verified`: `true`).
- **ExternalSourceRef**: Optional external context/retrieval attribution bound to a `CoReaderMessage` (`ref_index`, `evidence_kind`: `external_retrieval|general_context`, `title`, `url`, `domain`, `disclaimer`).
- **CoReaderUsageLedger**: Per-message telemetry & cost audit record (`id`, `user_id`, `thread_id`, `message_id`, `gateway_model`, `prompt_tokens`, `completion_tokens`, `latency_ms`, `ttft_ms`, `stripped_citations`, `estimated_cost_usd`, `billing_period`, `created_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (100% Citation Resolution Integrity)**: Across an automated test suite (including adversarial/hallucinated `locator_id` injections) and real English long-form article runs, 100% of rendered in-article citations resolve to valid `locator_id` blocks in the current `(article_id, content_version)`, and 100% of hallucinated or malformed citations are stripped/flagged before reaching the UI.
- **SC-002 (Clear Evidence Provenance)**: 100% of external-knowledge or external-retrieval claims are visually and semantically (including VoiceOver) distinguished from in-article `locator_id` citations, and "Article Only" mode produces 0 fabricated attributions on out-of-scope questions.
- **SC-003 (Interactive Citation Jump & Native UX)**: On real iPhone (sheet) and iPad (side panel) runs, tapping any verified citation chip jumps to and highlights the exact `locator_id` block in the reader without layout glitches, across Light/Dark/Sepia/Pure-Black themes and Dynamic Type.
- **SC-004 (Offline Safety & Isolation)**: Enabling Airplane Mode keeps reading, highlights, notes, and cached Co-Reader history 100% accessible while disabling new queries gracefully; security tests verify 0 cross-user thread reads and 0 Zone C text leakage into Zone A or shared caches.
- **SC-005 (Observable Baselines & Cost Discipline)**: Time-to-first-token (TTFT), full-response latency, token usage, stripped-citation rate, and per-query estimated USD cost are recorded via Cloudflare AI Gateway + `CoReaderUsageLedger` on real English long-form articles before locking production SLAs.
- **SC-006 (Structured Summary Cleanliness & Compatibility)**: In Worker regression tests and real-device acceptance, 100% of rendered Summary bullets contain zero `[[...]]`, `<<<...>>>`, or locator/control markers; cached summaries never cross the v1/v2 boundary; existing iOS clients continue to consume compatible `delta`/`done`/`error` SSE events until the UI Message Stream migration is complete.
- **SC-007 (Structured Q&A Protocol Integrity)**: In Worker regression tests and real-device acceptance, negotiated Q&A streams emit ordered UI Message Stream v1 text/data/finish parts and terminal `[DONE]`; 100% of rendered Q&A answers contain zero inline locator/control markers; citations and follow-ups arrive only in structured data parts or legacy adapter fields; hallucinated cited block IDs never render; and old unnegotiated iOS clients remain functional through the compatibility adapter.
- **SC-008 (Structured Translation & Entity Integrity)**: In Worker regression and post-deploy verification, 100% of emitted translation blocks correspond to requested `locator_id` values with zero duplicates, malformed batch output is never cached, cached blocks are not resent to the model, Markdown/CJK quality protection remains intact, terminal `done` is required for stream success, and entity-resolution invalid model output falls back without masking Gate D denial.

## Assumptions

- `001-article-import-and-library` provides `CanonicalArticle`, `ContentBlock` (`blk_v1_*`), and `TranscriptDocument` (`trn_v1_*`).
- `003-cross-language-reading` provides user preferred reading language and optional translated blocks (`locator_id`-aligned).
- `004-native-reader-audio-and-locator` provides the native SwiftUI reader, text selection menu, and programmatic `scrollTo(locator_id, highlight: true)` API.
- Specific underlying LLM model choices behind Cloudflare AI Gateway `/compat` (e.g., Gemini, OpenAI, Anthropic, Workers AI) are configurable without changing client contracts or domain logic (`ADR 0004`).
- Autonomous web-browsing agent workflows unrelated to reading comprehension are explicitly out of scope.
