# Implementation Plan: MCP OAuth 2.1 Only & Personal API Token / CLI Retirement

**Feature Spec**: [spec.md](spec.md)
**Related Issue**: [#925](https://github.com/alexj11324/readerPod/issues/925)
**ADR**: [ADR-0925](../../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md)
**Contracts**: [contracts/mcp-oauth-and-pat-retirement.yaml](contracts/mcp-oauth-and-pat-retirement.yaml)
**Status**: Phase 1 Design Complete (No production code or live infrastructure mutated yet)

---

## 1. Architectural Overview

```text
AI Agent Client (Claude Code / Cursor / Antigravity)
  │
  ├─ 1. POST /v1/mcp (unauthenticated)
  │     ◄── 401 Unauthorized
  │         WWW-Authenticate: Bearer resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"
  │
  ├─ 2. GET /.well-known/oauth-protected-resource/v1/mcp   (and root /.well-known/oauth-protected-resource)
  │     ◄── 200 OK { resource: "https://getreaderpod.app/v1/mcp",
  │                  authorization_servers: ["https://clerk.getreaderpod.app"],
  │                  bearer_methods_supported: ["header"] }
  │
  ├─ 3. OAuth 2.1 + PKCE + CIMD/DCR (browser consent) ──► Clerk Production (https://clerk.getreaderpod.app)
  │     ◄── RS256 OAuth Access Token (iss=https://clerk.getreaderpod.app, aud=https://getreaderpod.app/v1/mcp, sub=user_...)
  │
  └─ 4. POST /v1/mcp  (Authorization: Bearer <oauth_jwt>)
        │
        ▼
  Cloudflare Edge Worker (infra/workers/index.ts + mcp-oauth.ts + mcp-server.ts)
    ├─ Strict OAuth 2.1 JWT verify: RS256 JWKS + iss + aud === MCP_RESOURCE_URL + exp/nbf + valid sub
    ├─ Existing-owner admission: GET /v1/internal/accounts/product-session
    │     (internal X-Worker-Secret + X-ReaderPod-Api-User-Id: <verified_oauth_sub>, NO Authorization header)
    ├─ Zone C Folio Memory tools/resources ──► R2 users/<sub >/folio/memory.md
    └─ Library/Highlights/Save tools ──► Private Django Container
          (internal X-Worker-Secret + X-ReaderPod-Api-User-Id: <verified_oauth_sub>, NO OAuth Authorization header)

Retired Surfaces (Fail-Closed, Zero R2 Token Lookups):
  - Any Bearer rp_live_* / rp_pat_* anywhere ──► 401 Unauthorized (Edge + Django defense-in-depth)
  - Unauthenticated /v1/integrations/tokens* & /v1/library ──► 401 Unauthorized
  - Authenticated POST/DELETE /v1/integrations/tokens* & GET /v1/library ──► 410 Gone
  - Authenticated GET /v1/integrations/tokens ──► 404 Not Found (code: API_TOKENS_RETIRED; preserves shipped iOS 1.0.0 account deletion)
```

---

## 2. Module-by-Module Technical Design

### 2.1 Cloudflare Edge Worker (`infra/workers/`)
1. **New module `infra/workers/mcp-oauth.ts`** (single source of truth for MCP OAuth 2.1 & RFC 9728):
   - Constants & config helpers:
     - `DEFAULT_MCP_RESOURCE_URL = "https://getreaderpod.app/v1/mcp"`
     - `MCP_PROTECTED_RESOURCE_ROOT_PATH = "/.well-known/oauth-protected-resource"`
     - `MCP_PROTECTED_RESOURCE_SCOPED_PATH = "/.well-known/oauth-protected-resource/v1/mcp"`
     - `resolveCanonicalMcpResourceUrl(env)`: returns validated `https://` URL (or explicit `http://127.0.0.1` / `http://localhost` for local test harnesses only when configured via `env.MCP_RESOURCE_URL`), defaulting to `DEFAULT_MCP_RESOURCE_URL`. Never derives production resource URI from untrusted `Host` headers.
     - `buildMcpResourceMetadataUrl(resourceUrl)`: inserts `/.well-known/oauth-protected-resource` before `/v1/mcp`.
     - `buildMcpWwwAuthenticateHeader(resourceUrl, options?)`: builds RFC 9728 + RFC 6750 compliant `Bearer ... resource_metadata="..."` header.
   - `handleOAuthProtectedResourceMetadata(request, env)`:
     - Handles `GET`, `HEAD`, `OPTIONS` on both `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp`.
     - Validates `env.CLERK_ISSUER` is configured and passes `isAllowedClerkIssuer`; returns `503` (`Cache-Control: no-store`) if missing/invalid.
     - Returns RFC 9728 JSON document with `Content-Type: application/json; charset=utf-8`, `Cache-Control: public, max-age=300`, `Access-Control-Allow-Origin: *`.
   - `verifyMcpOAuthJwt(token, env)`:
     - Delegates cryptographic RS256 JWKS verification to shared Clerk verifier in `integrations.ts` (extended with optional `{ requiredAudience, rejectAudience, returnClaims }` options so there is zero duplicate JWT/JWKS code!).
     - Enforces mandatory `env.CLERK_ISSUER` match (fails closed if unset), exact `aud` match against `resolveCanonicalMcpResourceUrl(env)` (string or string-array `aud`), `exp`, `nbf`, and `validateFolioMemoryUserId(sub)`.

2. **`infra/workers/integrations.ts`**:
   - Extend `verifyClerkJWT(token, env, options?)` to parse and return `aud?: string | string[]` and enforce **fail-closed default MCP-audience isolation**:
     - `requiredAudience?: string`: when explicitly passed (only by `/v1/mcp` via `verifyMcpOAuthJwt`), require `aud` (string or array) to match `requiredAudience`.
     - **Default when `requiredAudience` is omitted**: automatically reject any JWT whose `aud` is exclusively the canonical MCP resource URI (`resolveCanonicalMcpResourceUrl(env)`, i.e. `https://getreaderpod.app/v1/mcp`, returning `{ ok: false, reason: "mcp_audience_not_allowed" }`). This single-source-of-truth default guarantees all non-MCP Edge call sites fail closed automatically — including `verifyOptionalEdgeAuth` (`infra/workers/index.ts:697`) and all 4 direct call sites: `initializeNativeProductAccount` (`index.ts:509`), `handleForwardingInbox` (`integrations.ts:1550`), `handleFolioMemoryRoute` (`folio-memory.ts:988`), and `resolveDiscoverSignalUserId` (`index.ts:845`).
     - `requireConfiguredIssuer?: boolean`: fail closed if `env.CLERK_ISSUER` is unset (used by `/v1/mcp`).
   - Delete all PAT primitives & storage code: `StoredApiTokenRecord`, `PublicApiToken`, `StoredTokenIndexEntry`, `PersonalApiTokenVerificationResult`, `AuthenticatedTokenOwnerResult`, `TOKEN_INDEX_R2_PREFIX`, `isPersonalApiTokenValue`, `extractPersonalApiToken`, `verifyPersonalApiToken`, `resolveAuthenticatedTokenOwner`, `readUserTokens`, `writeUserTokens`, `handleListApiTokens`, `handleCreateApiToken`, `handleRevokeApiToken`, `MAX_ACTIVE_TOKENS_PER_USER`, `ACTIVE_TOKEN_SCOPES`, `MAX_REVOKED_HISTORY_PER_USER`.
   - Add `retiredApiTokensResponse(status: 404 | 410)` returning `{"ok": false, "code": "API_TOKENS_RETIRED", "error_code": "API_TOKENS_RETIRED", "message": "Personal API tokens have been retired. Connect AI agents via OAuth 2.1 at /v1/mcp."}` with `Cache-Control: private, no-store`, `Vary: Authorization`.
   - Update `handleForwardingInbox`: Clerk JWT only (delete `personal_api_token` branch and `verifiedApiUserId`/`verifiedApiTokenScopes` options).
   - Update `handleIntegrationsRoute`: `/v1/integrations/tokens` (`GET` → `404`, `POST` → `410`) and `/v1/integrations/tokens/:id` (`DELETE` → `410`) — always reached ONLY after signed product auth (`401` when unauthenticated).

3. **`infra/workers/product-access.ts`**:
   - Remove the `/v1/integrations/tokens` and `/v1/integrations/tokens/:id` exemptions from `isProductOperatorRequest`.
   - Keep `isSignedProductRoute` returning `true` for `/v1/integrations/tokens*` and `/v1/library` so unauthenticated callers fail closed with `401` before reaching retirement handlers.

4. **`infra/workers/index.ts`**:
   - Before `isBackendReservedPath` / `/v1/` routing, match `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp` and delegate to `handleOAuthProtectedResourceMetadata(request, env)`.
   - Delete top-level `extractPersonalApiToken` / `verifyPersonalApiToken` pre-check (lines 5612-5630) and all `verifiedApiUserId` PAT wiring across `verifyOptionalEdgeAuth`, `resolveDiscoverSignalUserId`, `activeExportDirectory`, `handleLibraryImportWithEdgeSSOT`, `handleLibraryItemReextract`, `handleFolioMemoryRoute`, and `/v1/discover/related`.
   - In `verifyOptionalEdgeAuth`: rely on `verifyClerkJWT`'s default fail-closed MCP-audience rejection (so MCP OAuth tokens cannot authenticate non-MCP `/v1/*` routes across both `verifyOptionalEdgeAuth` and the 4 direct `verifyClerkJWT` call sites), and reject any non-JWT token (including `rp_live_*` and `rp_pat_*`) with `401`.
   - **Dedicated `/v1/mcp` route branch (before generic `isSignedProductRoute` gate)**:
     1. Rate-limit via `checkEdgeRateLimit(request, env, "mcp")`.
     2. Authenticate via `verifyMcpOAuthJwt` (returns `401` + RFC 9728 `WWW-Authenticate` on missing/invalid/expired/wrong-aud/PAT token).
     3. Verify existing active owner via `checkExistingProductOwner(request, env, oauthUserId)` with `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: oauthUserId` (and **without** forwarding the OAuth `Authorization` header); on `"denied"` return `401` + RFC 9728 `WWW-Authenticate`, on `"unavailable"` return `503`.
     4. Construct internal `fetchBackend` and `importUrl` callbacks that forward `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: oauthUserId` and strip inbound `Authorization` so Django sees only the verified internal Worker identity.
     5. Invoke `handleMcpRequest(request, env, { authenticatedUserId: oauthUserId, fetchBackend, importUrl })`.
   - Add `GET /v1/library` (normalized `endpointPath === "/v1/library"`), `/v1/integrations/tokens` (`GET` → `404`, `POST` → `410`), and `/v1/integrations/tokens/*` (`DELETE` → `410`) to `isStaticRetirement` (`infra/workers/index.ts:5663`) so `isSignedProductRoute` still rejects unauthenticated callers with `401` while authenticated callers bypass `checkExistingProductOwner` and receive deterministic static retirement responses with **zero Django Container calls** and **zero R2 I/O**:
     - Authenticated `GET /v1/library` → `410 Gone` (`code: "CLI_API_RETIRED"`, `Cache-Control: private, no-store`).
     - Authenticated `GET /v1/integrations/tokens` → `404 Not Found` (`code: "API_TOKENS_RETIRED"`, `Cache-Control: private, no-store`).
     - Authenticated `POST /v1/integrations/tokens` & `DELETE /v1/integrations/tokens/:id` → `410 Gone` (`code: "API_TOKENS_RETIRED"`, `Cache-Control: private, no-store`).

5. **`infra/workers/mcp-server.ts` & `infra/workers/folio-memory.ts`**:
   - Remove all `personal_api_token`, `isPersonalApiTokenValue`, `verifyPersonalApiToken`, and `tokenScopes` / `hasScope` code paths.
   - Update `MCP_SUPPORTED_PROTOCOL_VERSIONS` to `["2025-06-18", "2025-03-26", "2024-11-05"]` and `MCP_DEFAULT_PROTOCOL_VERSION = "2025-06-18"`.
   - Ensure standalone `handleMcpRequest` calls (in direct unit tests without `index.ts`) enforce `verifyMcpOAuthJwt` and emit RFC 9728 `WWW-Authenticate` headers on every `401`.
   - Keep all 7 MCP tools and 3 MCP resources functionally identical.

6. **`infra/workers/legal-pages.ts`**:
   - Update `/support` HTML copy (line 221) to remove `"personal API Access (REST API)"` and reference OAuth-backed AI agent connections (MCP).

### 2.2 Django Backend (`backend/`)
- **`backend/apps/accounts/auth.py`**:
  - Add an explicit fail-closed guard in `ClerkBearerAuth.__call__` and `authenticate`: if the inbound `Authorization` header carries `Bearer rp_live_*` or `Bearer rp_pat_*` (case-insensitive), immediately return `None` (`401`), even when `X-Worker-Secret` + `X-ReaderPod-Api-User-Id` are present.
  - Keep `_verified_worker_subject` strictly for internal Edge-to-Django Container calls (`X-Worker-Secret` + `X-ReaderPod-Api-User-Id`) used by Discover reading events, Discover catalog sync, RevenueCat membership projection, Folio Memory backend fetches, and Edge-verified OAuth 2.1 MCP tool subrequests. Update docstrings/comments to make clear PATs are retired.
  - Add `DirectClerkSessionBearerAuth(HttpBearer)` in `backend/apps/accounts/auth.py` that explicitly rejects any request carrying `X-Worker-Secret` or `X-ReaderPod-Api-User-Id` (even for an active existing owner), verifies a direct interactive Clerk session JWT via `_clerk_identity(token, enrollment=True)`, and resolves `active_product_profile(identity[0])`.
- **`backend/apps/sync/api.py`**:
  - Update `POST /v1/sync/account/erasure-requests` (`backend/apps/sync/api.py:481-483`) from `auth=ExistingClerkBearerAuth()` to `auth=DirectClerkSessionBearerAuth()` so account erasure requires a direct Clerk session JWT and rejects `X-Worker-Secret` / `X-ReaderPod-Api-User-Id` even for an active existing owner (matching `ClerkEnrollmentIdentityAuth` on `/v1/users/session/initialize`).
- **`backend/apps/accounts/tests/test_api_token_auth.py` & `backend/apps/sync/tests/test_sync_and_portability.py`**:
  - Replace/rename PAT forwarding assertions in `test_api_token_auth.py` to assert:
    1. `rp_live_*` and `rp_pat_*` are ALWAYS rejected (`401`) even with valid `X-Worker-Secret` + `X-ReaderPod-Api-User-Id`.
    2. Internal Edge-verified subject forwarding (`X-Worker-Secret` + `X-ReaderPod-Api-User-Id`, without PAT `Authorization`) still authenticates existing active owners and fails closed for unprovisioned/held owners and bad/missing secrets.
  - Add an explicit active-owner regression test in `backend/apps/sync/tests/test_sync_and_portability.py` proving `POST /v1/sync/account/erasure-requests` rejects `X-Worker-Secret` + `X-ReaderPod-Api-User-Id` with `401` even when the target `UserProfile` exists and is active.

### 2.3 iOS / iPadOS App & `ReaderPodCore` (`ios/`)
- **`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FolioMemoryModels.swift`**:
  - Delete `MCPAgentConfigurationBuilder.tokenPlaceholder`.
  - Update `MCPAgentConfigurationBuilder.configurationSnippet(for:endpointURL:)` to emit pure OAuth-only JSON snippets without `headers` or `Authorization`:
    - `.claudeCode`: `{"mcpServers":{"readerpod":{"type":"http","url":"<endpoint>"}}}`
    - `.cursor`: `{"mcpServers":{"readerpod":{"url":"<endpoint>"}}}`
    - `.antigravity`: `{"mcpServers":{"readerpod":{"serverUrl":"<endpoint>"}}}`
- **`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReaderPodLinks.swift`**:
  - Remove `libraryCommand(baseURL:)`.
  - Update `ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/ReaderPodLinksTests.swift` and `docs/testing/historical-properties.md` (`#764` entry, running `python3 scripts/verify-regression-history.py --strict-labels`).
- **`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/AppNetworkErrorCategory.swift`**:
  - Remove unused `.apiTokens` case and switch branches.
- **`ios/Apps/ReaderPodApp/Features/Profile/ProfileMCPSettingsView.swift`** (replaces deleted `ProfileAPIAndCLISettingsView.swift`):
  - Minimal `MCPAgentSettingsView` (`navigationTitle("Connect AI Agents (MCP)")`):
    - Section 1: Endpoint URL (`https://getreaderpod.app/v1/mcp`, selectable monospaced text) + `"Copy Endpoint"` button (`settings.mcp.copyEndpoint`).
    - Section 2: Segmented `MCPAgentClientKind` picker (`settings.mcp.clientPicker`) + OAuth-only JSON configuration snippet + `"Copy Configuration"` button (`settings.mcp.copyConfig`).
    - Footer: Concise OAuth 2.1 sign-in instruction (zero tokens, zero API keys, zero cURL).
- **`ios/Apps/ReaderPodApp/Features/Profile/ProfileConnectionsView.swift`**:
  - Replace `"API Access"` / `"REST API, MCP & cURL"` navigation link with `"Connect AI Agents (MCP)"` / `"Claude Code, Cursor & Antigravity"` navigating to `MCPAgentSettingsView()`.
- **`ios/Apps/ReaderPodApp/Services/IntegrationsService.swift` & `LiveServicesManager.swift` & `ProfileSheetView.swift` & `ReaderPodApp.swift`**:
  - Remove PAT DTOs/API methods (`PersonalAPITokenDTO`, `CreatedAPITokenDTO`, `listAPITokens`, `createAPIToken`, `revokeAPIToken`).
  - Remove `revokeEdgePersonalAPITokens` from `LiveServicesManager.deleteCurrentAccount()`.
  - Remove `"API tokens,"` from account deletion copy in `ProfileSheetView.swift`.
  - Update `ReaderPodApp.swift` debug route `"api_cli"` → `"mcp_agents"`.
  - Regenerate Xcode project from `ios/project.yml` via `xcodegen` if needed and update `Localizable.xcstrings` for all 7 locales (`en`, `zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`).

---

## 3. Delivery Sequence & Rollout Safety

| Phase | Scope | PR / Change Gate | Rollback Path |
|---|---|---|---|
| **Phase 1 (This PR)** | Spec `009`, ADR, Contracts, Roadmap updates (docs-only) | Standard PR + `scripts/adr-governance-check.sh` + SDD CI | Revert docs PR |
| **Phase 2 (PR A — Backend & Edge)** | Edge OAuth 2.1 + RFC 9728 + PAT/CLI retirement + Django PAT defense-in-depth + contract/unit/property tests | Full Backend CI (`Backend CI Gate`) + blind review; auto-deploys Worker + Django Container via protected `main` | Authorized paired Worker + Django rollback (per ADR-0564) |
| **Phase 3 (Separate Change ID — Live Clerk Config)** | Enable `aud_claim_enabled=true` (`https://getreaderpod.app/v1/mcp`) and `client_id_metadata_documents_advertised`/DCR=`true` on Clerk Production `ins_3NUJH1sR5gQUqisOOfy2nduLlPG` | Explicit human owner approval + named Change ID + live synthetic OAuth 2.1 verification of all 7 MCP tools | Toggle the 2 Clerk Production MCP settings back to `false` |
| **Phase 4 (PR B — iOS App & Core)** | Replace `ProfileAPIAndCLISettingsView.swift` with `ProfileMCPSettingsView.swift`, update `ReaderPodCore`, localizations, historical-properties, Simulator screenshots | Full iOS gates (`swift test --sanitize=thread`, `ios-architecture-guard.sh`, `verify-apple-gates.sh`, Simulator capture & independent visual review) | Revert iOS PR before App Store submission |
| **Phase 5 (Separate Change ID — R2 Hygiene)** | Purge legacy `integrations/tokens/*` and `integrations/token-index/*` keys in `readerpod-content` R2 | Explicit human owner approval + named Change ID (after Phase 2 confirms zero reads/writes) | N/A (all PATs already permanently retired in Phase 2) |

---

## 4. Governance & Domain Check Applicability

- **D1 (Runtime)**: `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`, Swift 6 strict concurrency, warnings as errors.
- **D2 (UI) & D8 (Visual Design)**: Live Simulator screenshots via `scripts/sim-capture.sh` across iPhone & iPad, Light & Dark, Default & AX3, `en` & `zh-Hans`, `performAccessibilityAudit()`, independent visual review.
- **D6 (Contracts)**: Breaking retirement documented in ADR + OpenAPI/contract YAML + `scripts/contract-check.sh` updated to cover `/.well-known/oauth-protected-resource*`, `/v1/mcp` OAuth 2.1 challenge, and retired token endpoints.
- **D7 (Release & CI)**: `scripts/adr-governance-check.sh`, `python3 scripts/verify-regression-history.py --strict-labels`, no live Clerk/Cloudflare/PlanetScale mutations without separate approved Change ID.
