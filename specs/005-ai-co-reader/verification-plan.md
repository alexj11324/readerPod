# Verification Plan: Issue `#107` AI SDK Structured Summary Migration

## Scope

This verification plan covers the Phase 1 migration bounded by `ADR-0107`: Edge Worker Summary generation through Vercel AI SDK structured output and Cloudflare AI Gateway `/compat`, while preserving the existing iOS `delta` / `done` / `error` SSE contract. It does not claim completion of the later Q&A UI Message Stream, translation-array, or entity-resolution migration phases.

## Required Automated Gates

1. **TypeScript contract/type gate**
   - Command: `cd infra && npm run typecheck`
   - Must pass with zero errors.
2. **Worker regression suite**
   - Command: `cd infra && npm test`
   - Must pass with zero failures.
3. **Golden prompt eval gate**
   - Command: `node scripts/ai-eval-gate.mjs`
   - Must pass with 100% prompt/dataset/golden-case success, including clean 4–5-bullet structured Summary examples with zero citation/control markers.
4. **Targeted AI handler assertions**
   - `/compat/chat/completions` is used for migrated Summary calls.
   - Request body uses OpenAI `response_format: json_schema` named `article_summary` and low reasoning effort.
   - Summary user messages are server-authoritative and contain no fake `Reader Question` or client-supplied prompt instructions.
   - `cf-aig-max-attempts`, `cf-aig-retry-delay`, `cf-aig-backoff`, and `cf-aig-skip-cache` are present.
   - Migrated Summary performs zero application-level `global/us` hedge attempts.
   - Streamed and final Summary markdown contains zero `[[...]]` or `<<<...>>>` markers.
   - Marker-contaminated structured output fails schema validation and is not written to R2.
   - R2 cache HIT avoids outbound model calls; `force_refresh` creates a fresh v2 cache entry.
   - Kill-switch activation returns HTTP 503 before any outbound `/compat` fetch.
5. **Cache-version assertions**
   - Worker keys use `cache/summaries/v2/`.
   - iOS disk cache uses `folio_summaries_v3.json`.

## Required Live/Staging Verification Before Production Enablement

Because live Cloudflare AI Gateway + Vertex structured-output behavior cannot be proven by unit mocks, perform this with production-safe credentials in staging or after CI deployment behind normal monitoring:

1. Trigger one explicit user-initiated Summary generation for a real English long-form article.
2. Confirm in Cloudflare AI Gateway logs that:
   - the request reaches the intended `readerpod-ai-gateway` gateway;
   - the model is `google-vertex-ai/google/gemini-3.8-flash` or the currently configured `AI_GATEWAY_MODEL`;
   - no unexpected provider fallback occurs;
   - request retries, if any, are Gateway-attributed rather than duplicated client calls.
3. Confirm the iOS Summary card renders 4–5 clean bullets with no citation/control markup.
4. Repeat with `zh-Hans` output and confirm no stray whitespace before CJK punctuation.
5. Force a provider/schema failure in a non-production environment and confirm the client receives a structured error without caching a partial answer.

## Explicitly Deferred Verification

- Cross-provider dynamic-route fallback is deferred until Gate D SKU pricing, structured-output compatibility, quality, and Cloudflare provider/region behavior are verified.
- Exact Vertex `global -> us` dynamic-route replication is not claimed because current Cloudflare dynamic-route documentation does not expose Vertex region/location selection in model nodes.
- Q&A UI Message Stream migration, translation `Output.array` migration, entity-resolution structured output, Exa/Firecrawl replacement evaluation, and deletion of legacy Q&A/translation parsing are later Issue `#107` phases.
