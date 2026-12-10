# ADR-0107: Vercel AI SDK Structured Output Through Cloudflare AI Gateway

- **Status**: Accepted
- **Date**: 2026-12-10
- **Related Issue**: `#107`
- **Owners**: Edge AI / Folio / Cost Governance

## Context

ReaderPod's Folio AI paths historically mixed handwritten Vertex AI request construction, handwritten SSE parsing, regex/state-machine cleanup for inline `[[locator_id]]` and `<<<FOLLOW_UPS>>>` markers, and application-level `global -> us -> global` hedging. This made the Summary protocol brittle and allowed marker pollution to reach the iOS client.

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
- preserve the legacy low-thinking/cost posture by explicitly sending provider-option `reasoningEffort: "low"` for Summary calls;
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

- migrated Summary calls use Gateway-native request retries through `/compat` and do not perform application-level region hedging;
- legacy unmigrated paths may temporarily retain existing application-level hedging until their own migration phase;
- cross-provider dynamic-route fallback is not enabled by default because Gate D SKU pricing, quality, grounding behavior, and structured-output compatibility must be verified per provider first;
- if Cloudflare later documents region-aware Vertex routing or ReaderPod verifies an equivalent dynamic-route configuration through a controlled spike, this ADR should be revisited.

### 5. External Search Is Not Treated as a Google-only Capability

Google Web Search is not architecturally indispensable. Future Chat Ask grounding may use Exa, Firecrawl, or another verified provider behind explicit cost governance and quality evaluation. No unverified Exa/Firecrawl dependency is introduced in Phase 1.

## Consequences

1. Phase 1 replaces the Summary generation path with AI SDK structured output while preserving the current outbound SSE shape for existing iOS clients.
2. Summary no longer emits citations or follow-up questions as model-controlled inline markup. The structured summary output contains clean bullets only.
3. Q&A, translation, and entity resolution remain on legacy paths until later phases of Issue `#107`; deleting their regex/state machines before migration would break existing behavior.
4. Any future dynamic-route fallback requires a Gate D SKU registry entry, price verification, structured-output compatibility verification, and quality evaluation for every fallback provider/model.
5. Production deployment remains CI-only through `.github/workflows/deploy-cloudflare.yml`; no local production `wrangler deploy` is permitted.
6. Permanent tests must assert:
   - `/compat/chat/completions` is used for migrated Summary calls;
   - OpenAI `response_format: json_schema` is emitted;
   - Gateway retry headers are present;
   - migrated Summary does not perform app-level `global/us` hedging;
   - outbound legacy SSE events remain compatible with current iOS clients;
   - kill-switch/budget failures close before outbound fetches.

## References

- [Cloudflare AI Gateway request handling and retry headers](https://developers.cloudflare.com/ai-gateway/configuration/request-handling/)
- [Cloudflare AI Gateway dynamic routing](https://developers.cloudflare.com/ai-gateway/features/dynamic-routing/)
- [Cloudflare AI Gateway Google Vertex AI provider endpoint shapes](https://developers.cloudflare.com/ai-gateway/usage/providers/google-vertex-ai/)
- [Google OpenAI-compatible Chat Completions supported parameters](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/migrate/openai/overview)
- [Vercel AI SDK structured output](https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data)
