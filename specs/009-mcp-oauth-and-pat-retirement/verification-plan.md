# Verification Plan: MCP OAuth 2.1 Only & Personal API Token / CLI Retirement

**Traceability**: [Issue #925](https://github.com/alexj11324/readerPod/issues/925) · [ADR-0925](../../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md) · [spec.md](spec.md) · [plan.md](plan.md) · [tasks.md](tasks.md) · [contracts/mcp-oauth-and-pat-retirement.yaml](contracts/mcp-oauth-and-pat-retirement.yaml)

---

## 1. Contract & Automated Test Matrix

| Requirement | Hermetic Automated Check | Pass Criteria |
| --- | --- | --- |
| **Phase 1 Governance** | `bash scripts/adr-governance-check.sh` | Exit 0: 0 ADR numbering collisions, 1:1 GitHub Issue binding, registered in `docs/adr/README.md`, zero unresolved clarification markers in `spec.md`, zero hardcoded local paths. |
| **FR-001 (Zero PAT Auth)** | Edge tests: `mcp-server.test.mjs`, `integrations-emulate.test.mjs`, `folio-memory.test.mjs`, `ai-handlers.test.mjs`, `bugfix-invariants.property.test.mjs` | `Bearer rp_live_*` and `Bearer rp_pat_*` return `401` everywhere with **0 R2 `get`/`put` calls** (spy-verified), even if legacy token objects exist in R2. Static grep confirms `verifyPersonalApiToken` / `isPersonalApiTokenValue` absent from `infra/workers/*.ts`. |
| **FR-002 (Retired Token Endpoints & iOS 1.0.0 Safety)** | Edge tests: `retired-integrations.test.mjs`, `product-access.test.mjs`, `scripts/contract-check.sh` | Unauthenticated `GET`/`POST`/`DELETE /v1/integrations/tokens*` and `X-Worker-Secret` bypass attempts return `401`. Authenticated `POST /v1/integrations/tokens` and `DELETE /v1/integrations/tokens/:id` return `410` (`API_TOKENS_RETIRED`, `Cache-Control: private, no-store`, 0 R2 I/O). Authenticated `GET /v1/integrations/tokens` returns `404` (`API_TOKENS_RETIRED`, 0 R2 I/O) — verified compatible with shipped iOS 1.0.0 `LiveServicesManager.deleteCurrentAccount()`. |
| **FR-003 (CLI Route Retirement)** | Edge tests: `product-access.test.mjs`, `retired-integrations.test.mjs` | Unauthenticated `GET /v1/library` returns `401`; authenticated `GET /v1/library` returns `410` (`CLI_API_RETIRED`, 0 Django calls). `GET /v1/library/items` continues to return `200` for valid Clerk session JWTs. |
| **FR-004 (Django PAT Defense-in-Depth & Erasure Direct-Session Guard)** | `cd backend && uv run pytest apps/accounts/tests/test_api_token_auth.py apps/accounts/tests/test_product_api_access.py apps/accounts/tests/test_native_product_initialization.py apps/extended/tests/test_forwarded_newsletter_ownership.py apps/sync/tests/test_sync_and_portability.py -q` | Any request with `Authorization: Bearer rp_live_*` or `rp_pat_*` returns `401` even with valid `X-Worker-Secret` + `X-ReaderPod-Api-User-Id`. Internal Edge-verified subject forwarding without PAT header still authenticates active existing owners on ordinary routes and rejects unprovisioned/erased owners and bad secrets. Explicit active-owner regression test in `test_sync_and_portability.py` proves `POST /v1/sync/account/erasure-requests` rejects `X-Worker-Secret` + `X-ReaderPod-Api-User-Id` with `401` even when the target `UserProfile` is active. |
| **FR-006 (RFC 9728 Metadata)** | Edge tests: `mcp-server.test.mjs`, `ploy-proxy.test.mjs`, `scripts/contract-check.sh` | `GET`/`HEAD` on `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp` return `200` with exact `resource`, `authorization_servers`, `bearer_methods_supported: ["header"]`, `Cache-Control: public, max-age=300`, CORS headers, and never proxy to Ploy. Missing/invalid `CLERK_ISSUER` returns `503`. Non-GET/HEAD/OPTIONS returns `405`. |
| **FR-007 & FR-008 (OAuth 2.1 Challenge & Strict JWT Validation)** | Edge tests: `mcp-server.test.mjs` (using generated RSA-2048 JWKS keypair & local mock JWKS fetch) | Every `401` on `/v1/mcp` includes `WWW-Authenticate: Bearer ... resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"` and `Cache-Control: private, no-store`. Accepts valid RS256 JWT with exact `iss` and matching `aud` (both string and array). Rejects missing `aud`, wrong `aud`, trailing-slash `aud`, wrong `iss`, expired `exp`, future `nbf`, `HS256`/`none`, invalid signature, key-rotation mismatch, and ordinary Clerk session JWTs lacking MCP `aud`. |
| **FR-009 (Owner Admission & Fail-Closed Audience Isolation)** | Edge tests: `mcp-server.test.mjs`, `product-access.test.mjs`, `integrations-emulate.test.mjs`, `folio-memory.test.mjs`, `native-product-initialization.test.mjs`, `discover.test.mjs` | Valid OAuth JWT for unprovisioned/erased owner returns `401` (with RFC 9728 `WWW-Authenticate`) and never provisions a profile. Django unreachable during admission returns `503`. Valid MCP-audience OAuth JWT is rejected with `401` by `verifyClerkJWT` default across ALL non-MCP call sites: `/v1/library/items`, `/v1/users/session/initialize` (`initializeNativeProductAccount`), `/v1/integrations/forwarding/inbox` and `/v1/extended/newsletters/inbox` (`handleForwardingInbox`), `/v1/folio/memory` (`handleFolioMemoryRoute` standalone & routed), Discover reading events (`resolveDiscoverSignalUserId`), and `/v1/sync/account/erasure-requests`. |
| **FR-010 (All 7 MCP Tools & 3 Resources)** | Edge tests: `mcp-server.test.mjs` | Under valid OAuth 2.1 JWT + active owner receipt, `initialize` (`2025-06-18`, `2025-03-26`, `2024-11-05`), `ping`, `tools/list`, `tools/call` for all 7 tools (`save_url`, `search_library`, `get_article`, `list_highlights`, `get_reading_memory`, `update_reading_memory`, `recall_reading_context`), `resources/list`, and `resources/read` for all 3 resources succeed and isolate data strictly by `sub`. Verify internal Django subrequests omit caller's OAuth `Authorization` header and carry `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <sub>`. |
| **FR-011 & FR-012 (iOS UI, Core & Localizations)** | `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`, Xcode unit tests (`FolioMemoryAndMCPTests`), `scripts/ios-architecture-guard.sh`, `scripts/verify-apple-gates.sh`, `python3 scripts/verify-regression-history.py --strict-labels` | `MCPAgentConfigurationBuilder` outputs valid OAuth-only JSON for Claude Code, Cursor, Antigravity with zero `headers`/`Authorization`/`<YOUR_API_TOKEN>`/`rp_live_`. All 7 locales (`en`, `zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`) pass localization test. `ReaderPodLinks` historical property update passes `--strict-labels`. Zero static guard or SwiftLint warnings. |
| **D2 / D8 Visual & Accessibility Verification (PR B)** | `scripts/sim-capture.sh` on booted iPhone & iPad simulators + `XCUIApplication.performAccessibilityAudit()` + independent reviewer visual critique | Live captures of `Settings → Connections` and `Connect AI Agents (MCP)` across iPhone/iPad, Light/Dark, Default/AX3, `en`/`zh-Hans`. Zero clipping, zero token UI remnants, accessible tap targets (≥ 44pt), passing accessibility audit. |

---

## 2. Exact Command Suites (Run Non-Interactively per Phase)

### Phase 1 (Docs / Spec / ADR PR)
```bash
bash scripts/adr-governance-check.sh
python3 scripts/verify-regression-history.py
```

### Phase 2 (PR A — Edge & Django)
```bash
cd infra && npx tsc --noEmit -p tsconfig.json
cd infra && node --import ./workers/__tests__/ts-loader.mjs --test \
  workers/__tests__/mcp-server.test.mjs \
  workers/__tests__/integrations-emulate.test.mjs \
  workers/__tests__/folio-memory.test.mjs \
  workers/__tests__/ai-handlers.test.mjs \
  workers/__tests__/retired-integrations.test.mjs \
  workers/__tests__/product-access.test.mjs \
  workers/__tests__/native-product-initialization.test.mjs \
  workers/__tests__/discover.test.mjs \
  workers/__tests__/ploy-proxy.test.mjs \
  workers/__tests__/bugfix-invariants.property.test.mjs
cd backend && uv run ruff check .
cd backend && uv run pytest \
  apps/accounts/tests/test_api_token_auth.py \
  apps/accounts/tests/test_product_api_access.py \
  apps/accounts/tests/test_native_product_initialization.py \
  apps/extended/tests/test_forwarded_newsletter_ownership.py \
  apps/sync/tests/test_sync_and_portability.py -q
bash scripts/contract-check.sh
```

### Phase 4 (PR B — iOS & Core)
```bash
swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread
python3 scripts/reader-test-impact.py --base origin/main
bash scripts/ios-architecture-guard.sh
bash scripts/supply-chain-and-release-guard.sh
node scripts/test-gate-c-guards.mjs
bash scripts/verify-apple-gates.sh --validate-only
bash scripts/verify-apple-gates.sh --self-test
python3 scripts/verify-regression-history.py --strict-labels
```

---

## 3. Live Production Acceptance (Phase 3 — Separate Approved Change ID)

Only after Phase 2 is deployed via protected Backend CI AND the separate owner-approved Clerk Production Change ID enables `aud_claim_enabled` and `client_id_metadata_documents_advertised`/DCR on `ins_3NUJH1sR5gQUqisOOfy2nduLlPG`:
1. Confirm `curl -sSf https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp` and `https://getreaderpod.app/.well-known/oauth-protected-resource` return exact RFC 9728 metadata.
2. Confirm `curl -i -sS -X POST https://getreaderpod.app/v1/mcp` returns `401` with `WWW-Authenticate: Bearer resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"`.
3. Confirm `curl -i -sS -H "Authorization: Bearer rp_live_synthetic_invalid_probe" -X POST https://getreaderpod.app/v1/mcp` returns `401`.
4. Confirm `https://clerk.getreaderpod.app/.well-known/oauth-authorization-server` advertises PKCE (`S256`) and client registration (`registration_endpoint` / CIMD).
5. Using a scoped synthetic test account (never customer data), complete an OAuth 2.1 + PKCE authorization flow in an MCP client (e.g. Claude Code / Cursor / Antigravity), inspect token `iss` + `aud` (without logging/committing secrets), verify all 7 MCP tools succeed, and confirm the same OAuth access token is rejected (`401`) on `GET /v1/library/items`.
6. Record exact Worker version, Django image digest, Clerk `check_mcp_server` status (`configured`), and observed probe results separately from CI status.
