# ADR-0925: OAuth 2.1–Only MCP Server (Clerk Production) & Complete Personal API Token / CLI Retirement

- **Status**: Proposed (Phase 1 design complete; implementation & Clerk Production activation tracked separately)
- **Date**: 2026-12-22
- **Related Issue**: `#925`
- **Owners**: Edge Gateway (`infra/workers/`), Backend Auth (`backend/apps/accounts/`), iOS Profile & Core (`ios/`)
- **Specification**: [specs/009-mcp-oauth-and-pat-retirement/spec.md](../../specs/009-mcp-oauth-and-pat-retirement/spec.md)
- **Updates**: [ADR 0003](0003-ios-local-storage-auth-and-observability.md), [ADR-0307](ADR-0307-signed-in-product-access.md)

## Context

ReaderPod previously supported long-lived static Personal API Tokens (`rp_live_*` secrets stored as SHA-256 hashes in Cloudflare R2 under `integrations/tokens/{userKey}.json` and `integrations/token-index/{sha256}.json`), a REST/CLI cURL shortcut (`GET /v1/library`, `ReaderPodLinks.libraryCommand`), an iOS token management UI (`ProfileAPIAndCLISettingsView.swift`), and dual-mode MCP authentication (`rp_live_*` PAT or Clerk JWT) on `https://getreaderpod.app/v1/mcp`.

Operating static Personal API Tokens introduces avoidable security and architecture risk:
1. **Static, non-expiring secrets**: PATs lack PKCE browser consent, audience restriction (RFC 8707), short-lived token rotation, and standard OAuth revocation ergonomics.
2. **Duplicate identity plane**: Maintaining a bespoke R2 token registry + secondary lookup index duplicates Clerk's authoritative identity plane, conflicting with ADR 0003's single-IdP principle.
3. **Native MCP OAuth 2.1 ecosystem**: Claude Code, Cursor, and Antigravity natively discover and complete OAuth 2.1 + PKCE via RFC 9728 Protected Resource Metadata and Client ID Metadata Documents (CIMD) / Dynamic Client Registration (DCR).
4. **Shipped-client safety constraint**: Already-shipped App Store iOS 1.0.0 builds invoke `GET /v1/integrations/tokens` during in-app account deletion (`LiveServicesManager.deleteCurrentAccount()`, `LiveServicesManager.swift:1474`), where HTTP `404` proceeds cleanly to account erasure while HTTP `410` throws `AccountDeletionError.tokenRevocationFailed` and blocks deletion (App Store Guideline 5.1.1(v)).

## Decision

1. **Retire Personal API Tokens and CLI Access Completely (Fail-Closed, Zero R2 Token Lookups)**:
   - Remove all PAT minting, listing, revocation, R2 verification, and CLI helper paths across Cloudflare Edge (`infra/workers/integrations.ts`, `index.ts`, `folio-memory.ts`, `mcp-server.ts`, `product-access.ts`), iOS (`ProfileAPIAndCLISettingsView.swift`, `IntegrationsService.swift`, `LiveServicesManager.swift`, `ReaderPodLinks.swift`, `AppNetworkErrorCategory.swift`, `ProfileSheetView.swift`), and `/support` legal copy (`infra/workers/legal-pages.ts`).
   - Reject every non-JWT static bearer token (explicitly including `rp_live_*` and `rp_pat_*`) with `401 Unauthorized` (`Cache-Control: private, no-store`) and **zero** R2 reads across Edge AND Django (`backend/apps/accounts/auth.py` defense-in-depth, even if internal headers are attached).
   - Remove `/v1/integrations/tokens*` from `isProductOperatorRequest` (`infra/workers/product-access.ts`).
   - Endpoint retirement semantics (preserving ADR-0307 unauthenticated fail-closed behavior AND shipped iOS 1.0.0 account deletion):
     - Unauthenticated `GET`/`POST`/`DELETE /v1/integrations/tokens*` and `GET /v1/library` → `401 Unauthorized` (`WWW-Authenticate: Bearer`).
     - Authenticated `POST /v1/integrations/tokens`, `DELETE /v1/integrations/tokens/:id`, and `GET /v1/library` → `410 Gone` (`code: "API_TOKENS_RETIRED"` / `"CLI_API_RETIRED"`, `Cache-Control: private, no-store`, zero R2/Django I/O).
     - Authenticated `GET /v1/integrations/tokens` → `404 Not Found` (`code: "API_TOKENS_RETIRED"`, `Cache-Control: private, no-store`, zero R2 I/O) to guarantee zero regression for in-app account deletion on shipped iOS 1.0.0 clients.
     - `/v1/users/me/api-tokens*` remains non-existent and fails closed.
2. **Migrate `https://getreaderpod.app/v1/mcp` to OAuth 2.1 ONLY Backed by Clerk Production**:
   - Serve public RFC 9728 Protected Resource Metadata on **both** `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp` (`GET`/`HEAD`/`OPTIONS`, `Cache-Control: public, max-age=300`, `Access-Control-Allow-Origin: *`), advertising `resource: "https://getreaderpod.app/v1/mcp"`, `authorization_servers: ["https://clerk.getreaderpod.app"]`, and `bearer_methods_supported: ["header"]`. Fail closed with `503` if `CLERK_ISSUER` is unconfigured.
   - Return RFC 9728 `WWW-Authenticate: Bearer [error="invalid_token", ..., ]resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"` on every `401` from `/v1/mcp` (bypassing generic bare `WWW-Authenticate: Bearer`).
   - Enforce strict OAuth 2.1 RS256 JWKS verification on `/v1/mcp`: exact `iss === CLERK_ISSUER`, exact `aud` matching canonical `MCP_RESOURCE_URL` (`https://getreaderpod.app/v1/mcp`, string or array), valid `exp`/`nbf`, and valid `sub`. Reject ordinary Clerk session JWTs without MCP `aud` on `/v1/mcp`, and enforce **fail-closed default audience isolation** inside `verifyClerkJWT` (rejecting exclusive MCP-audience tokens by default unless `requiredAudience` is explicitly passed for `/v1/mcp`) so every non-MCP Edge call site (`verifyOptionalEdgeAuth`, `initializeNativeProductAccount`, `handleForwardingInbox`, `handleFolioMemoryRoute`, and `resolveDiscoverSignalUserId`) rejects MCP OAuth tokens automatically.
   - Preserve ADR-0307 existing-owner admission: after OAuth JWT verification on `/v1/mcp`, Edge checks `GET /v1/internal/accounts/product-session` via the private Django Container using `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <verified_oauth_sub>` (stripping the caller's OAuth `Authorization` header). Never auto-provision a `UserProfile` via MCP; held/erased/unprovisioned owners fail closed with `401`.
   - Preserve all 7 existing MCP tools (`save_url`, `search_library`, `get_article`, `list_highlights`, `get_reading_memory`, `update_reading_memory`, `recall_reading_context`) and 3 MCP resources (`readerpod://memory`, `readerpod://library/recent`, `readerpod://highlights/recent`) strictly scoped to `sub`, forwarding internal tool subrequests to the private Django Container via `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <verified_oauth_sub>` (stripped of OAuth `Authorization`).
   - Retain `backend/apps/accounts/auth.py` `_verified_worker_subject` strictly for internal Edge-to-Django Container calls (Discover reading events, Discover catalog sync, RevenueCat membership projection, Folio Memory backend fetches, and Edge-verified OAuth MCP tool subrequests) — never PATs, never external client headers, and never `/v1/users/session/initialize` or `POST /v1/sync/account/erasure-requests` (which moves from `ExistingClerkBearerAuth()` to a new `DirectClerkSessionBearerAuth()` rejecting `X-Worker-Secret` and `X-ReaderPod-Api-User-Id` even for active owners).
   - Advertise MCP protocol versions `["2025-06-18", "2025-03-26", "2024-11-05"]` (default `"2025-06-18"`).
3. **Separate Live Clerk Production Activation Gate (Approved Change ID Required)**:
   - Verified live state on Clerk Production `ins_3NUJH1sR5gQUqisOOfy2nduLlPG`: `oauth_jwt_access_tokens: true`, `pkce_required: true`, currently `status: "not_configured"` due to 2 blockers:
     1. `aud_claim_enabled` (`false` → `true`, bound to `https://getreaderpod.app/v1/mcp`)
     2. `client_id_metadata_documents_advertised` / DCR (`false` → `true`)
   - Enabling these 2 Clerk Production toggles (and later purging legacy R2 `integrations/tokens/*` and `integrations/token-index/*` objects) MUST occur under separate explicit owner-approved Change IDs with documented rollback, never during design or code PRs.
4. **Minimal OAuth-Only iOS Settings Surface**:
   - Remove `API Access` / `API Tokens` / `CLI` completely from iOS (`ProfileAPIAndCLISettingsView.swift`, token DTOs/APIs, `ReaderPodLinks.libraryCommand`).
   - Replace with `ProfileMCPSettingsView.swift` (`MCPAgentSettingsView`) under `Settings → Connections → Connect AI Agents (MCP)` showing only the canonical endpoint URL and zero-token OAuth JSON snippets for Claude Code, Cursor, and Antigravity across all 7 required locales.

## Consequences

- **Positive**: Eliminates all static long-lived bearer secrets and custom R2 token auth infrastructure; achieves standards-compliant MCP OAuth 2.1 + PKCE + RFC 9728 discovery on ReaderPod's single Clerk Production IdP; enforces strict audience isolation between MCP OAuth tokens and native app session tokens; protects shipped iOS 1.0.0 account deletion from HTTP 410 breakage.
- **Breaking Contract Impact**: Existing `rp_live_*` PATs, `/v1/integrations/tokens*`, and CLI `GET /v1/library` stop working immediately upon Phase 2 deploy. Users connecting AI agents authenticate via OAuth 2.1 browser sign-in once Phase 3 (Clerk Production Change ID) activates.
- **Permanent CI / Test Guards**:
  - `scripts/contract-check.sh` verifies RFC 9728 metadata, `/v1/mcp` OAuth 2.1 `WWW-Authenticate` challenges, and fail-closed retired token endpoints.
  - Edge & Django suites verify zero R2 I/O on PATs, strict `iss` + `aud` + RS256 JWKS + existing-owner admission, audience isolation, all 7 MCP tools under OAuth 2.1, and Django rejection of `rp_live_*`/`rp_pat_*`.
  - iOS `ReaderPodCore` TSan tests, `FolioMemoryAndMCPTests`, `scripts/verify-regression-history.py --strict-labels` (updating `#764` in `docs/testing/historical-properties.md`), and live Simulator visual/accessibility verification lock the zero-token UI contract.
