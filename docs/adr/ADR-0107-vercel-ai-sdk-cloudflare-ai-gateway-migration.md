# ADR-0107: Vercel AI SDK Structured Output Through Cloudflare AI Gateway

- **Status**: Accepted
- **Date**: 2026-12-10
- **Related Issue**: `#107`
- **Owners**: Edge AI / Folio / Cost Governance

## Context

ReaderPod's Folio AI, translation, and entity-resolution paths historically mixed handwritten Vertex AI request construction, handwritten SSE/JSON parsing, regex/state-machine cleanup for inline `[[locator_id]]` and `<<<FOLLOW_UPS>>>` markers, private `%%` translation separators, and application-level `global -> us -> global` hedging. This made the protocols brittle and allowed marker pollution or malformed partial output to reach clients.

Issue `#107` requires migration to Vercel AI SDK official practices while preserving ReaderPod's Cloudflare-first architecture, Gate D cost governance, cache/version isolation, and existing native iOS SSE compatibility. The user additionally directed that Google Web Search is replaceable and that Cloudflare AI Gateway native retry/routing/fallback should be preferred where its documented capabilities permit.

## Decision

### 1. Provider Foundation

ReaderPod Edge Workers will use Vercel AI SDK 7 with `@ai-sdk/openai-compatible` as the shared provider foundation for migrated structured-output workloads.

The provider factory (`infra/workers/ai/provider.ts`) MUST:

- target the Cloudflare AI Gateway OpenAI-compatible endpoint:
  `https://gateway.ai.cloudflare.com/v1/<account>/<gateway>/compat`;
- authenticate with `cf-aig-authorization` and the configured gateway token;
- omit the OpenAI `Authorization`/`apiKey` header in BYOK mode so the gateway token is never mistaken for a provider credential;
- forward `cf-aig-byok-alias` whenever configured;
- set `cf-aig-skip-cache` for user-triggered generation paths unless a deliberate cache policy is introduced;
- delegate transient upstream retries to Cloudflare AI Gateway using `cf-aig-max-attempts`, `cf-aig-retry-delay`, and `cf-aig-backoff`;
- use `maxRetries: 0` at migrated AI SDK call sites so SDK-level retries do not duplicate Gateway-native retry attempts;
- preserve the legacy low-thinking/cost posture by explicitly sending provider-option `reasoningEffort: "low"` for migrated generation calls;
- preserve Gate D fail-closed admission (`admitEdgeVertexCall`) before any outbound AI call and reconcile every admitted request.

`/compat` is retained intentionally for this migration even though Cloudflare documents newer single-model REST API paths: it is the documented gateway-scoped OpenAI-compatible shape used by ReaderPod's existing Django client, remains required for dynamic-route invocation, and allows least-privilege gateway authentication without broad Cloudflare API access.

### 2. Structured Output, Not Regex Extraction

Migrated generation paths MUST use AI SDK structured output (`Output.object` / `Output.array`) and Zod validation. Google's official OpenAI-compatible Vertex documentation explicitly supports `response_format` values `json_object` and `json_schema`; ReaderPod's Summary schema is non-recursive and intentionally simple enough for that documented boundary. Phase 1 Summary uses:

- `streamText` + `Output.object` + `partialOutputStream` for incremental server-side rendering;
- `generateText` + `Output.object` for non-SSE Summary responses;
- a schema that permits only plain-prose `bullets`, not inline citation markers or control tokens;
- server-authoritative Summary prompts that ignore client-supplied compatibility question text instead of treating it as a fake user instruction.

The server may adapt validated structured output into ReaderPod's existing legacy outbound SSE events (`delta` / `done` / `error`) during the iOS compatibility window. This adaptation is a protocol bridge only; it MUST NOT reintroduce handwritten upstream SSE parsing or regex-based extraction of model control markup.

### 3. Summary Cache and Prompt Version Isolation

The Summary migration changes output semantics. Therefore:

- Worker R2 cache keys move from `cache/summaries/v1/` to `cache/summaries/v2/`;
- `FOLIO_SUMMARY_PROMPT_VERSION` moves to `2026-12-10.ai-sdk-v1`;
- iOS disk cache moves from `folio_summaries_v2.json` to `folio_summaries_v3.json`.

Old caches are intentionally abandoned rather than migrated because cached marker-contaminated or citation-oriented responses must not be reinterpreted as clean structured summaries.

### 4. Cloudflare Native Retry, Routing, and Fallback Boundary

Official Cloudflare documentation verifies that AI Gateway supports request retries and dynamic-route model fallbacks. However, the documented dynamic-route model node schema exposes only provider/model/timeout/retries-oriented fields and does **not** expose Vertex AI `location` or region selection. Consequently, the existing exact `global -> us -> global` Vertex-region hedge cannot be faithfully represented as a documented Cloudflare dynamic route today.

Therefore:

- migrated Summary, Q&A, translation, and entity-resolution calls use Gateway-native request retries through `/compat` and do not perform application-level region hedging;
- cross-provider dynamic-route fallback is not enabled by default because Gate D SKU pricing, quality, grounding behavior, and structured-output compatibility must be verified per provider first;
- if Cloudflare later documents region-aware Vertex routing or ReaderPod verifies an equivalent dynamic-route configuration through a controlled spike, this ADR should be revisited.

### 5. Folio Q&A Uses Structured Output Plus UI Message Stream v1

Phase 2 migrates Folio Q&A to the same AI SDK structured-output boundary as Summary:

- server-side policy is passed through `instructions`; untrusted article context is carried in the current user message while real conversation turns are passed as native multi-turn `messages`; the fake single-user-prompt conversation-history serialization is removed for migrated Q&A;
- the structured output schema contains clean `answerMarkdown`, `citedBlockIds`, and `suggestedFollowUps` fields;
- the server validates final structured output with Zod, resolves citation aliases, drops hallucinated/unknown block IDs, and derives quoted snippets from canonical article blocks;
- the model is explicitly forbidden from emitting `[[locator_id]]`, `[1]`, `<<<FOLLOW_UPS>>>`, or other control markers inside `answerMarkdown`.

New iOS clients explicitly negotiate Vercel AI SDK UI Message Stream v1 with `X-ReaderPod-AI-Protocol: vercel-ui-v1`. The negotiated response is standard SSE with `x-vercel-ai-ui-message-stream: v1` and carries `start`, `text-start`, `text-delta`, `text-end`, custom `data-citations`, custom `data-follow-ups`, `finish` or `error`, and terminal `[DONE]` events. External retrieval sources, when a verified provider is later enabled, must use standard `source-url` parts rather than private markup.

Old iOS clients that do not send the negotiation header continue to receive ReaderPod's legacy `delta` / `done` / `error` SSE shape. That compatibility adapter is generated from the same validated structured output; it is not a second generation path and does not parse upstream provider SSE or extract model markers with regexes.

The native iOS decoder is pure Swift in `ReaderPodCore` (`VercelUIMessageStreamDecoder`) and consumes UI Message Stream v1 byte-incrementally through the existing `SSEEventParser`. No JavaScript or web dependency is added to the Apple client.

### 6. Translation Arrays and Entity Resolution Use Structured Output

Phase 3 migrates block translation to `Output.array` with a `block_translations` schema whose elements contain exact `locator_id` and `translated_text` fields. AI SDK represents root arrays in object form (`{ elements: [...] }`) because most providers cannot reliably generate a root array directly. Streaming uses `elementStream`, which emits complete schema-validated elements as they finish; ReaderPod therefore preserves progressive block-level outbound SSE but no longer emits intra-paragraph token deltas. This is an intentional protocol simplification: quality validation, Markdown marker protection, CJK validation, cache behavior, and the external cached/model `block` events remain authoritative.

The deleted `%%` separator, `<source_paragraphs>` wire format, handwritten Vertex stream parsing, and application-level translation hedge state machine must not be reintroduced. Cached blocks are emitted before model output and are never sent back to the model. Omitted, duplicate, malformed, or quality-failed structured elements are never cached; bounded single-block structured retries may recover independent paragraphs without accepting malformed batch output.

Entity resolution uses `generateText` + `Output.object` with an `entity_resolution` Zod schema for `display_name`, `is_personal_site`, optional `feed_url`, and optional `avatar_url`. Invalid or unavailable model output falls back to deterministic HTML metadata extraction; Gate D admission errors remain fail-closed instead of being hidden as deterministic fallbacks.

### 7. External Search Is Not Treated as a Google-only Capability

Google Web Search is not architecturally indispensable and is not preserved in migrated Q&A. Future Chat Ask grounding may use Exa, Firecrawl, or another verified provider behind explicit cost governance and quality evaluation. Until that provider decision is verified, migrated Q&A answers from article context plus carefully bounded general knowledge and emits no external `source-url` parts. No unverified Exa/Firecrawl dependency is introduced in Phases 1–3.

## Consequences

1. Phase 1 replaces the Summary generation path with AI SDK structured output while preserving the current outbound SSE shape for existing iOS clients.
2. Summary no longer emits citations or follow-up questions as model-controlled inline markup. The structured summary output contains clean bullets only.
3. Phase 2 Q&A no longer uses Google Web Search, fake serialized conversation history, handwritten Vertex SSE parsing, or regex extraction of inline citation/follow-up markers.
4. Phase 3 translation and entity resolution no longer use handwritten Vertex response parsing, `%%` separators, JSON regex/state-machine extraction, or application-level translation region hedging. Translation streaming clients receive progressive complete blocks rather than intra-paragraph deltas.
5. Phase 4 removes the remaining iOS locator-stripping regex patch. `FolioMarkdownNormalizer` survives only as a pure CJK/CommonMark emphasis normalizer; schema validation at the Edge is the authoritative marker-contamination boundary, and client rendering must not silently rewrite legitimate `blk_v*` / `seg_v*` prose.
6. Any future dynamic-route fallback requires a Gate D SKU registry entry, price verification, structured-output compatibility verification, and quality evaluation for every fallback provider/model.
7. Production deployment remains CI-only through `.github/workflows/deploy-cloudflare.yml`; no local production `wrangler deploy` is permitted.
8. Permanent tests must assert:
   - `/compat/chat/completions` is used for migrated Summary/Q&A/translation/entity-resolution calls;
   - OpenAI `response_format: json_schema` is emitted;
   - Gateway retry headers are present;
   - migrated generation does not perform app-level `global/us` hedging;
   - outbound legacy SSE events remain compatible with current iOS clients;
   - negotiated Q&A responses emit UI Message Stream v1 headers, ordered text/data/finish parts, terminal `[DONE]`, native multi-turn `messages`, and no fake conversation-history wrapper;
   - the pure Swift decoder handles byte-split CJK text, structured data parts, `source-url`, errors, aborts, and `[DONE]`;
   - translation uses `Output.array` / `elementStream`, emits only complete validated block elements, preserves cache ordering and quality/Markdown/CJK validation, and deletes the `%%` / `<source_paragraphs>` wire format;
   - entity resolution uses schema-validated structured output with deterministic fallback only for model/schema unavailability, not Gate D denial;
   - kill-switch/budget failures close before outbound fetches;
   - iOS `FolioMarkdownNormalizer` has no locator-stripping regex path while CJK emphasis normalization remains regression-tested.

## References

- [Cloudflare AI Gateway request handling and retry headers](https://developers.cloudflare.com/ai-gateway/configuration/request-handling/)
- [Cloudflare AI Gateway dynamic routing](https://developers.cloudflare.com/ai-gateway/features/dynamic-routing/)
- [Cloudflare AI Gateway Google Vertex AI provider endpoint shapes](https://developers.cloudflare.com/ai-gateway/usage/providers/google-vertex-ai/)
- [Google OpenAI-compatible Chat Completions supported parameters](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/migrate/openai/overview)
- [Vercel AI SDK structured output](https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data)
- [Vercel AI SDK UI Message Stream](https://ai-sdk.dev/docs/reference/ai-sdk-ui/ui-message-stream)
