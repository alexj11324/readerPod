# Verification Plan: Issue `#107` AI SDK Structured Summary + Folio Q&A Migration

## Scope

This verification plan covers the migration bounded by `ADR-0107`:

1. Edge Worker Summary generation through Vercel AI SDK structured output and Cloudflare AI Gateway `/compat`, while preserving the existing iOS `delta` / `done` / `error` SSE contract.
2. Edge Worker Folio Q&A generation through server-authoritative instructions, native multi-turn model messages, Zod-validated structured output, explicit UI Message Stream v1 negotiation, and a same-output legacy SSE compatibility adapter.
3. Pure Swift incremental decoding of UI Message Stream v1 in `ReaderPodCore` without adding JavaScript dependencies to the Apple client.

It does not claim completion of translation-array, entity-resolution, or external Exa/Firecrawl retrieval migration phases.

## Required Automated Gates

1. **TypeScript contract/type gate**
   - Command: `cd infra && npm run typecheck`
   - Must pass with zero errors.
2. **Worker regression suite**
   - Command: `cd infra && npm test`
   - Must pass with zero failures.
3. **Golden prompt eval gate**
   - Command: `node scripts/ai-eval-gate.mjs`
   - Must pass with 100% prompt/dataset/golden-case success, including clean structured Summary examples and structured Q&A examples with zero citation/control markers.
4. **Targeted AI handler assertions**
   - `/compat/chat/completions` is used for migrated Summary/Q&A calls.
   - Request bodies use OpenAI `response_format: json_schema` named `article_summary` or `folio_chat_response` and low reasoning effort.
   - Summary user messages are server-authoritative and contain no fake `Reader Question` or client-supplied prompt instructions.
   - Q&A uses `instructions` plus native multi-turn `messages`; the outbound model request contains no fake `<conversation_history>` single-user-prompt serialization.
   - `cf-aig-max-attempts`, `cf-aig-retry-delay`, `cf-aig-backoff`, and `cf-aig-skip-cache` are present.
   - Migrated Summary/Q&A perform zero application-level `global/us` hedge attempts and zero duplicate AI SDK retries.
   - Streamed and final Summary/Q&A markdown contain zero `[[...]]` or `<<<...>>>` markers.
   - Marker-contaminated structured output fails schema validation and is not written to R2 or rendered as a successful answer.
   - R2 Summary cache HIT avoids outbound model calls; `force_refresh` creates a fresh v2 cache entry.
   - Kill-switch activation returns HTTP 503 before any outbound `/compat` fetch for non-stream, legacy-stream, and UI-stream variants.
5. **Cache-version assertions**
   - Worker keys use `cache/summaries/v2/`.
   - iOS disk cache uses `folio_summaries_v3.json`.
6. **UI Message Stream v1 assertions**
   - Negotiated requests send `X-ReaderPod-AI-Protocol: vercel-ui-v1` and receive `x-vercel-ai-ui-message-stream: v1`.
   - Streams include ordered `start`, `text-start`, incremental `text-delta`, `text-end`, `data-citations`, `data-follow-ups`, terminal `finish` or `error`, and `[DONE]`.
   - `source-url` parts are reserved for verified external retrieval and decode into external-source metadata.
   - Unnegotiated clients receive legacy `delta` / `done` / `error` SSE derived from the same validated structured output.
   - Hallucinated or unknown `citedBlockIds` never reach either client protocol.
7. **Pure Swift decoder assertions**
   - Command: `swift test --package-path ios/Packages/ReaderPodCore --filter VercelUIMessageStreamDecoderTests`
   - Byte-split CJK text, structured data parts, `source-url`, errors, aborts, unsupported metadata, and `[DONE]` decode correctly.
   - Command for concurrency regression: `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`
8. **iOS build acceptance**
   - ReaderPodApp Debug simulator build succeeds after `xcodegen generate` without committing generated Xcode/SwiftPM artifacts.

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
5. Trigger one explicit user-initiated Folio Q&A stream from the new iOS client and confirm:
   - the request carries `X-ReaderPod-AI-Protocol: vercel-ui-v1`;
   - the answer progressively renders clean Markdown;
   - citation chips appear only for valid article blocks;
   - follow-up suggestions render from structured data parts rather than inline markers.
6. Repeat Q&A with `zh-Hans` and multi-turn history; confirm the answer uses the current question as authoritative and prior turns only as context.
7. Force a provider/schema failure in a non-production environment and confirm both clients receive a structured error without caching or rendering a partial answer as success.
8. Verify an unnegotiated legacy client or protocol-forcing test still receives legacy SSE successfully after deployment.

## Explicitly Deferred Verification

- Cross-provider dynamic-route fallback is deferred until Gate D SKU pricing, structured-output compatibility, quality, and Cloudflare provider/region behavior are verified.
- Exact Vertex `global -> us` dynamic-route replication is not claimed because current Cloudflare dynamic-route documentation does not expose Vertex region/location selection in model nodes.
- Translation `Output.array` migration and entity-resolution structured output are later Issue `#107` phases.
- Exa/Firecrawl external retrieval remains deferred until provider choice, privacy behavior, quality, and Gate D SKU approval are verified; until then UI streams support `source-url` decoding but the server emits no external source parts.
