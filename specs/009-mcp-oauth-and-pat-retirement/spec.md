# Feature Specification: MCP OAuth 2.1 Only & Personal API Token / CLI Retirement

**Feature ID**: `009-mcp-oauth-and-pat-retirement`
**Related Issue**: [#925](https://github.com/alexj11324/readerPod/issues/925)
**ADR**: [ADR-0925](../../docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md)
**Priority**: P0 (Security, Auth Architecture & Contract Hardening)
**Status**: Phase 1 Design Complete (Implementation Pending Separate PRs & Clerk Change ID)
**Depends On**: [ADR 0003](../../docs/adr/0003-ios-local-storage-auth-and-observability.md), [ADR-0307](../../docs/adr/ADR-0307-signed-in-product-access.md), [ADR-0564](../../docs/adr/ADR-0564-separate-deploy-from-high-risk-exposure.md)
**Constitution & Governance**: Inherits [Constitution](../../.specify/memory/constitution.md) and [Architecture Governance](../../docs/architecture/governance.md).

---

## 1. Problem Statement & Goals

ReaderPod previously exposed long-lived static Personal API Tokens (minted with prefix `rp_live_*`, stored as SHA-256 hashes in Cloudflare R2 under `integrations/tokens/{userKey}.json` and `integrations/token-index/{sha256}.json`), a REST/CLI cURL helper (`GET /v1/library`, `ReaderPodLinks.libraryCommand`), and dual-auth MCP access (`rp_live_*` PAT or Clerk JWT) on `https://getreaderpod.app/v1/mcp`.

Static bearer secrets create unnecessary security and operational surface area:
- Non-expiring static tokens cannot enforce per-client PKCE consent, short-lived rotation, or audience binding.
- Maintaining a bespoke R2 token registry + secondary index duplicates Clerk's authoritative identity plane (contradicting ADR 0003's "no second identity provider" principle).
- Modern MCP clients (Claude Code, Cursor, Antigravity) natively support the MCP OAuth 2.1 Authorization Specification (RFC 9728 Protected Resource Metadata + RFC 8707 Resource Indicators + PKCE + Client ID Metadata Documents / Dynamic Client Registration).

### Binding Goals
1. **Complete Retirement of Personal API Tokens & CLI Access**: Eliminate all Personal API Token issuance, listing, revocation, R2 verification, and CLI cURL surfaces across Cloudflare Edge (`infra/workers/`), Django (`backend/`), OpenAPI/contracts, legal/support copy, and iOS (`ios/`). All non-JWT static tokens (including `rp_live_*` and `rp_pat_*`) MUST fail closed with `401 Unauthorized` and zero R2 lookups.
2. **OAuth 2.1–Only Remote MCP Server**: Migrate `https://getreaderpod.app/v1/mcp` to **OAuth 2.1 ONLY** backed by ReaderPod's existing Clerk Production instance (`https://clerk.getreaderpod.app`, instance `ins_3NUJH1sR5gQUqisOOfy2nduLlPG`), serving RFC 9728 Protected Resource Metadata at both `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp`, advertising `WWW-Authenticate: Bearer resource_metadata="..."` on `401`, and enforcing strict JWT `iss` + `aud` + RS256 JWKS + `exp`/`nbf` + existing-owner admission (ADR-0307) while preserving all 7 MCP tools and 3 MCP resources.
3. **Minimal OAuth-Only iOS Settings Surface**: Remove `API Access` / `API Tokens` / `CLI` from iOS Profile settings completely and replace it with a minimal, zero-token `Connect AI Agents (MCP)` entry displaying the MCP endpoint URL and OAuth-only client setup instructions for Claude Code, Cursor, and Antigravity.

---

## 2. Verified Live Clerk Production Prerequisite State

Read-only verification of Clerk Production instance `ins_3NUJH1sR5gQUqisOOfy2nduLlPG` (`https://clerk.getreaderpod.app`) via `check_mcp_server` established:
- **Already active**: `oauth_jwt_access_tokens: true`, `pkce_required: true`.
- **Current MCP readiness**: `status: "not_configured"` due to **2 blockers** that MUST be enabled under a **separate owner-approved Change ID** (never mutated during SDD design or ordinary code PRs):
  1. `aud_claim_enabled`: `false` → `true` (binding OAuth 2.1 access token `aud` claim to `https://getreaderpod.app/v1/mcp`).
  2. `client_id_metadata_documents_advertised` / Dynamic Client Registration (DCR): `false` → `true` (allowing Claude Code, Cursor, and Antigravity to register and complete OAuth 2.1 + PKCE cleanly without manual client provisioning).

---

## 3. Scope & Explicit Non-Goals

### In Scope
- Cloudflare Edge Worker (`infra/workers/index.ts`, `infra/workers/mcp-server.ts`, `infra/workers/integrations.ts`, `infra/workers/folio-memory.ts`, `infra/workers/product-access.ts`, `infra/workers/legal-pages.ts`, new `infra/workers/mcp-oauth.ts`).
- Django Backend (`backend/apps/accounts/auth.py`, `backend/apps/sync/api.py`, and tests).
- iOS / iPadOS App & Core Package (`ios/Apps/ReaderPodApp/Features/Profile/`, `ios/Apps/ReaderPodApp/Services/`, `ios/Apps/ReaderPodApp/ReaderPodApp.swift`, `ios/Packages/ReaderPodCore/`, `ios/project.yml`, `Localizable.xcstrings`, tests).
- Contracts & Governance (`specs/009-mcp-oauth-and-pat-retirement/contracts/`, `scripts/contract-check.sh`, `docs/testing/historical-properties.md`).

### Explicit Non-Goals
- Mutating live Clerk, Cloudflare, or PlanetScale production settings in this Phase 1 spec PR.
- Building a custom OAuth 2.1 Authorization Server, custom consent screen, or second user database (Clerk remains the sole IdP per ADR 0003).
- Auto-provisioning `UserProfile` records from MCP OAuth tokens (native iOS `POST /v1/users/session/initialize` remains the sole account creation entry per ADR-0307).
- Changing third-party integration credentials unrelated to ReaderPod PATs (e.g., Gmail OAuth for newsletters, Readwise export token, or `BrowserExtensionToken`).
- Changing the functional behavior, schemas, or Zone B/C isolation of the 7 existing MCP tools (`save_url`, `search_library`, `get_article`, `list_highlights`, `get_reading_memory`, `update_reading_memory`, `recall_reading_context`) or 3 MCP resources (`readerpod://memory`, `readerpod://library/recent`, `readerpod://highlights/recent`).
- Removing internal Edge-to-Django Container identity bridging (`X-Worker-Secret` + `X-ReaderPod-Api-User-Id`) for non-PAT internal Edge subsystems (Discover reading events, Discover catalog sync, RevenueCat membership projection, Folio Memory backend reads, and Edge-verified OAuth MCP tool subrequests).

---

## 4. Functional Requirements

### A. Personal API Token (PAT) & CLI Complete Retirement
- **FR-001 (Zero Active PAT Auth Paths)**: Remove `isPersonalApiTokenValue`, `extractPersonalApiToken`, `verifyPersonalApiToken`, `resolveAuthenticatedTokenOwner`, `readUserTokens`, `writeUserTokens`, `handleListApiTokens`, `handleCreateApiToken`, `handleRevokeApiToken`, and all `personal_api_token` branches from `infra/workers/integrations.ts`, `infra/workers/index.ts`, `infra/workers/folio-memory.ts`, and `infra/workers/mcp-server.ts`. Every non-JWT bearer credential — explicitly including `rp_live_*` and `rp_pat_*` — MUST fail closed with `401 Unauthorized` (`Cache-Control: private, no-store`, `Vary: Authorization`) and **zero** R2 reads.
- **FR-002 (Retired Token Management Endpoints & Shipped-iOS Account Deletion Safety)**:
  - All unauthenticated requests to `/v1/integrations/tokens`, `/v1/integrations/tokens/:id`, and `/v1/users/me/api-tokens*` MUST fail closed with `401 Unauthorized` (`WWW-Authenticate: Bearer`, `Cache-Control: private, no-store`) before any retirement status is emitted (preserving ADR-0307).
  - Remove `/v1/integrations/tokens*` from `isProductOperatorRequest` in `infra/workers/product-access.ts` so `X-Worker-Secret` cannot mint, list, or bypass retirement.
  - Authenticated `POST /v1/integrations/tokens` and `DELETE /v1/integrations/tokens/:id` MUST return `410 Gone` with `{"ok": false, "code": "API_TOKENS_RETIRED", "error_code": "API_TOKENS_RETIRED", "message": "Personal API tokens have been retired. Connect AI agents via OAuth 2.1 at /v1/mcp."}`, `Cache-Control: private, no-store`, and **zero** R2 reads/writes.
  - Authenticated `GET /v1/integrations/tokens` MUST return `404 Not Found` with the same `API_TOKENS_RETIRED` JSON envelope, `Cache-Control: private, no-store`, and **zero** R2 reads/writes. **Rationale**: Already-shipped App Store iOS 1.0.0 builds execute `GET /v1/integrations/tokens` inside `LiveServicesManager.deleteCurrentAccount()` (`LiveServicesManager.swift:1474`) and treat `404` as "no tokens to revoke" while treating `410` as a fatal `AccountDeletionError.tokenRevocationFailed` that blocks in-app account deletion (App Store Guideline 5.1.1(v)).
  - Any request to `/v1/users/me/api-tokens*` (which does not exist in Django or Edge) MUST remain unrouted/fail-closed (`401` unauthenticated, `404`/`410` authenticated) and MUST NEVER be created.
- **FR-003 (CLI Convenience Route Retirement)**: Retire the CLI-only `GET /v1/library` alias (`infra/workers/index.ts:5711`): unauthenticated requests return `401 Unauthorized`; authenticated requests return `410 Gone` (`code: "CLI_API_RETIRED"`, `Cache-Control: private, no-store`) with zero Django forwarding. Ordinary native app route `GET /v1/library/items` remains completely unchanged.
- **FR-004 (Django PAT Defense-in-Depth & Internal Bridge Scoping)**:
  - In `backend/apps/accounts/auth.py`, `ClerkBearerAuth` MUST explicitly reject (`return None` → `401`) any request whose `Authorization` header carries a retired static token prefix (`rp_live_*` or `rp_pat_*`), even if `X-Worker-Secret` and `X-ReaderPod-Api-User-Id` are also supplied.
  - Retain `_verified_worker_subject` strictly as an **internal Edge-to-Django Container bridge** for verified JWT/service contexts (Discover reading events, Discover catalog sync, RevenueCat membership projection, Folio Memory backend fetches, and Edge-verified OAuth 2.1 MCP tool subrequests). External client-supplied `X-Worker-Secret` and `X-ReaderPod-Api-User-Id` headers MUST continue to be stripped by `buildContainerForwardRequest` and rejected by `ClerkEnrollmentIdentityAuth` (`/v1/users/session/initialize`) and service-only endpoints (`_verify_email_worker_auth`, Discover operating policy/catalog).
  - Update `POST /v1/sync/account/erasure-requests` (`backend/apps/sync/api.py:481-483`) from `ExistingClerkBearerAuth()` to a direct-Clerk-session-only auth class (`DirectClerkSessionBearerAuth`, rejecting `X-Worker-Secret` and `X-ReaderPod-Api-User-Id` even for an active existing owner) so neither `/v1/sync/account/erasure-requests` nor `/v1/users/session/initialize` ever accepts bridged worker headers or non-session tokens.
- **FR-005 (Historical R2 Token Store Retirement)**: Code MUST perform zero reads and zero writes to `integrations/tokens/*` and `integrations/token-index/*`. After production deployment of the code retirement, a separate operator-approved maintenance action (Change ID gated) will purge legacy objects under those two R2 prefixes.

### B. OAuth 2.1–Only MCP Server (`https://getreaderpod.app/v1/mcp`)
- **FR-006 (RFC 9728 Protected Resource Metadata)**:
  - Serve public, unauthenticated discovery metadata on **both**:
    - `GET` / `HEAD` `/.well-known/oauth-protected-resource`
    - `GET` / `HEAD` `/.well-known/oauth-protected-resource/v1/mcp`
  - Support `OPTIONS` CORS preflight (`Access-Control-Allow-Origin: *`, `Access-Control-Allow-Methods: GET, HEAD, OPTIONS`) and return `405 Method Not Allowed` (`Allow: GET, HEAD, OPTIONS`) for other methods.
  - Response headers: `Content-Type: application/json; charset=utf-8`, `Cache-Control: public, max-age=300`, `Access-Control-Allow-Origin: *`.
  - Required JSON fields:
    - `resource`: canonical MCP resource URI (`https://getreaderpod.app/v1/mcp`, sourced from validated `MCP_RESOURCE_URL` config or canonical origin — never blindly reflecting untrusted `Host` headers).
    - `authorization_servers`: `[normalized(env.CLERK_ISSUER)]` (production: `["https://clerk.getreaderpod.app"]`).
    - `bearer_methods_supported`: `["header"]` (strictly rejecting query/body token transport).
    - `scopes_supported`: `["openid", "profile", "email"]`.
    - `resource_name`: `"ReaderPod MCP Server"`.
    - `resource_documentation`: `"https://getreaderpod.app/support"`.
  - Fail closed with `503 Service Unavailable` (`Cache-Control: no-store`) if `env.CLERK_ISSUER` is unset or invalid.
  - Preserve `isBackendReservedPath` in `infra/workers/ploy-proxy.ts` so `/.well-known/*` NEVER proxies to the Ploy marketing site.
- **FR-007 (RFC 9728 `WWW-Authenticate` Challenge on `/v1/mcp` 401s)**:
  - Every `401 Unauthorized` response from `/v1/mcp` (across `GET`, `POST`, `DELETE`, missing auth, malformed auth, expired token, wrong `iss`, wrong/missing `aud`, invalid signature, retired `rp_live_*`/`rp_pat_*` token, or unprovisioned/erased owner) MUST include:
    - `Cache-Control: private, no-store`
    - `Vary: Authorization`
    - `WWW-Authenticate` carrying `resource_metadata="<canonical_origin>/.well-known/oauth-protected-resource/v1/mcp"`:
      - Missing header: `Bearer resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"`
      - Invalid/expired/rejected token: `Bearer error="invalid_token", error_description="<safe reason>", resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"`
  - `/v1/mcp` MUST bypass the generic `isSignedProductRoute` early `401` in `infra/workers/index.ts` (which emits bare `WWW-Authenticate: Bearer` without `resource_metadata`) and execute its dedicated OAuth 2.1 + existing-owner admission gate BEFORE any JSON-RPC parsing, protocol metadata, or user data access.
- **FR-008 (Strict OAuth 2.1 JWT Validation on `/v1/mcp`)**:
  - Accept **ONLY** Clerk OAuth 2.1 RS256 JWTs presented via `Authorization: Bearer <jwt>`.
  - Validate cryptographically and structurally:
    1. `header.alg === "RS256"` (reject `none`, `HS256`, etc.).
    2. Signature verified against Clerk JWKS (`env.CLERK_JWKS_URL` or `${CLERK_ISSUER}/.well-known/jwks.json`, 5-minute TTL cache with single refresh on `kid` miss).
    3. `iss` exact-matches normalized `env.CLERK_ISSUER` (fail closed if `CLERK_ISSUER` is missing!).
    4. `aud` strictly matches canonical MCP resource URI (`https://getreaderpod.app/v1/mcp`), supporting both RFC 7519 string (`aud === resource`) and array (`Array.isArray(aud) && aud.includes(resource)`) forms. Reject missing `aud`, mismatched `aud`, or tokens with only unrelated audiences (including ordinary interactive Clerk session JWTs without MCP `aud`).
    5. `exp` is a finite numeric timestamp strictly greater than current Unix seconds; if `nbf` is present, `nbf <= nowSec`.
    6. `sub` is a non-empty string passing `validateFolioMemoryUserId(sub)` (no path traversal, control chars, or whitespace).
- **FR-009 (Existing-Owner Admission & Audience Isolation)**:
  - After JWT verification on `/v1/mcp`, Edge MUST verify existing active owner status against private Django `GET /v1/internal/accounts/product-session` using `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <verified_oauth_sub>` (NOT forwarding the OAuth `Authorization` header).
  - Unprovisioned subjects or accounts under `ErasureRequest` hold MUST receive `401 Unauthorized` (with RFC 9728 `WWW-Authenticate`); MCP MUST NEVER auto-provision a `UserProfile`. If Django admission is unreachable, fail closed with `503 Service Unavailable`.
  - **Audience Isolation on Non-MCP Routes (Fail-Closed by Default)**: `verifyClerkJWT` MUST reject any JWT whose `aud` is scoped exclusively to the canonical MCP resource URI (`https://getreaderpod.app/v1/mcp`) **by default** unless `requiredAudience` is explicitly requested (only on `/v1/mcp`). This automatically fails closed (`401 Unauthorized`) across every Edge auth call site — `verifyOptionalEdgeAuth`, `initializeNativeProductAccount` (`/v1/users/session/initialize`), `handleForwardingInbox` (`/v1/integrations/forwarding/inbox` and `/v1/extended/newsletters/inbox`), `handleFolioMemoryRoute` (`/v1/folio/memory*`), and `resolveDiscoverSignalUserId` (Discover reading events) — preventing MCP OAuth tokens from calling any non-MCP product API.
- **FR-010 (Full Preservation of All 7 MCP Tools & 3 MCP Resources)**:
  - Under verified OAuth 2.1 authentication, all 7 existing tools MUST work cleanly and strictly scoped to the verified `sub`:
    1. `search_library`
    2. `get_article`
    3. `list_highlights`
    4. `save_url`
    5. `get_reading_memory`
    6. `update_reading_memory`
    7. `recall_reading_context`
  - All 3 existing resources (`readerpod://memory`, `readerpod://library/recent`, `readerpod://highlights/recent`) MUST work cleanly under verified OAuth 2.1 authentication.
  - Internal backend subrequests initiated by `/v1/mcp` tools (`fetchBackend`, `importUrl`) MUST authenticate to the private Django Container using `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <verified_oauth_sub>` and MUST strip the caller's OAuth `Authorization` header before forwarding to Django.
  - Negotiate MCP protocol versions `["2025-06-18", "2025-03-26", "2024-11-05"]` (defaulting to `"2025-06-18"` for modern OAuth 2.1 clients while preserving compatibility with `"2025-03-26"` and `"2024-11-05"`).

### C. iOS Profile Settings & Copy Cleanup
- **FR-011 (Remove API Access / API Tokens / CLI UI Completely)**:
  - Remove `APIAndCLISettingsView` (`ios/Apps/ReaderPodApp/Features/Profile/ProfileAPIAndCLISettingsView.swift`), token creation sheet, token list/revocation UI, and CLI cURL quickstart.
  - Remove `PersonalAPITokenDTO`, `CreatedAPITokenDTO`, `listAPITokens()`, `createAPIToken(name:)`, `revokeAPIToken(id:)` from `ios/Apps/ReaderPodApp/Services/IntegrationsService.swift`.
  - Remove `revokeEdgePersonalAPITokens(bearerToken:)` from `ios/Apps/ReaderPodApp/Services/LiveServicesManager.swift` (and clean unused helper structs/errors).
  - Remove `ReaderPodLinks.libraryCommand(baseURL:)` from `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReaderPodLinks.swift` and update `docs/testing/historical-properties.md` (`#764` entry) cleanly.
  - Remove unused `.apiTokens` case from `AppNetworkErrorCategory` (`ios/Packages/ReaderPodCore/Sources/ReaderPodCore/AppNetworkErrorCategory.swift`).
  - Remove `"API tokens,"` wording from account deletion confirmation copy in `ios/Apps/ReaderPodApp/Features/Profile/ProfileSheetView.swift`.
  - Update `infra/workers/legal-pages.ts` (`/support`) to replace `"personal API Access (REST API)"` with accurate OAuth-backed AI agent (MCP) wording.
- **FR-012 (Minimal OAuth-Only `Connect AI Agents (MCP)` View)**:
  - In `ios/Apps/ReaderPodApp/Features/Profile/ProfileConnectionsView.swift`, replace the `"API Access"` (`"REST API, MCP & cURL"`) row with `"Connect AI Agents (MCP)"` (subtitle `"Claude Code, Cursor & Antigravity"`, SF Symbol `"sparkles"` or `"cpu"` / `"link"`).
  - Create `ios/Apps/ReaderPodApp/Features/Profile/ProfileMCPSettingsView.swift` (`MCPAgentSettingsView`), registered in `ios/project.yml` and `ReaderPodApp.swift` debug routes (`"mcp_agents"`):
    - Displays canonical MCP Endpoint URL (`https://getreaderpod.app/v1/mcp`) with `"Copy Endpoint"` button (`accessibilityIdentifier("settings.mcp.copyEndpoint")`).
    - Displays segmented client picker (`Claude Code`, `Cursor`, `Antigravity`, `accessibilityIdentifier("settings.mcp.clientPicker")`) and OAuth-only JSON configuration snippet with `"Copy Configuration"` button (`accessibilityIdentifier("settings.mcp.copyConfig")`).
    - Explains OAuth 2.1 browser sign-in flow concisely — **zero** static tokens, **zero** `<YOUR_API_TOKEN>` placeholders, **zero** `Authorization` headers, **zero** network fetches on screen open.
    - Uses `DesignTokens`, Dynamic Type (Default through AX3), VoiceOver labels, Light/Dark modes, iPhone + iPad adaptive layout, and localized strings across all 7 required locales (`en`, `zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`).
  - Update `MCPAgentConfigurationBuilder` in `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FolioMemoryModels.swift` to remove `tokenPlaceholder` and emit OAuth-only JSON snippets containing ONLY the endpoint URL/transport (zero `headers`, zero `Authorization`, zero `<YOUR_API_TOKEN>`, zero `rp_live_`).

---

## 5. Acceptance Scenarios & Critical Failure Paths

1. **Unauthenticated MCP Discovery (RFC 9728)**:
   - `GET /.well-known/oauth-protected-resource` and `GET /.well-known/oauth-protected-resource/v1/mcp` both return `200 OK` with `resource: "https://getreaderpod.app/v1/mcp"`, `authorization_servers: ["https://clerk.getreaderpod.app"]`, `bearer_methods_supported: ["header"]`.
   - `POST /v1/mcp` or `GET /v1/mcp` without `Authorization` returns `401` with `WWW-Authenticate: Bearer resource_metadata="https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp"` and `Cache-Control: private, no-store`.
2. **Strict OAuth 2.1 JWT Enforcement**:
   - Valid Clerk OAuth 2.1 RS256 JWT (`iss = https://clerk.getreaderpod.app`, `aud = https://getreaderpod.app/v1/mcp`, active `UserProfile`) authenticates `initialize`, `tools/list`, all 7 `tools/call` tools, `resources/list`, and all 3 `resources/read` resources scoped strictly to `sub`.
   - Missing `aud`, wrong `aud` (e.g., `https://other.example/mcp` or `https://getreaderpod.app/v1/mcp/`), wrong `iss`, expired `exp`, future `nbf`, `HS256`/`none` alg, invalid signature, or Clerk session JWT without MCP `aud` all return `401` with RFC 9728 `WWW-Authenticate: Bearer error="invalid_token", ..., resource_metadata="..."`.
   - Valid OAuth 2.1 JWT for an unprovisioned subject or held/erased account returns `401` without creating a `UserProfile`.
   - Valid MCP OAuth 2.1 JWT presented to a non-MCP route (e.g., `GET /v1/library/items`, `POST /v1/sync/account/erasure-requests`, `GET /v1/folio/memory`) returns `401`.
3. **Zero Active PAT / CLI Paths**:
   - `Authorization: Bearer rp_live_...` and `Authorization: Bearer rp_pat_...` return `401` on `/v1/mcp`, `/v1/folio/memory`, `/v1/integrations/forwarding/inbox`, `/v1/library/items`, `/v1/library`, and Django `ClerkBearerAuth` (even if paired with `X-Worker-Secret`), performing zero R2 lookups.
   - Unauthenticated `/v1/integrations/tokens*` and `/v1/library` return `401`.
   - Authenticated `POST /v1/integrations/tokens`, `DELETE /v1/integrations/tokens/:id`, and `GET /v1/library` return `410 Gone` with zero R2/Django side effects.
   - Authenticated `GET /v1/integrations/tokens` returns `404 Not Found` (`code: "API_TOKENS_RETIRED"`) with zero R2 reads so shipped iOS 1.0.0 `deleteCurrentAccount()` succeeds without regression.
4. **iOS UI & Localization Parity**:
   - `Settings → Connections` shows `Connect AI Agents (MCP)` and zero references to `API Access`, `API Tokens`, `Create Token`, `cURL`, or `<YOUR_API_TOKEN>`.
   - `MCPAgentSettingsView` renders cleanly across iPhone & iPad, Light & Dark, Default & AX3, and all 7 locales, passing `performAccessibilityAudit()`.
   - Generated snippets for Claude Code, Cursor, and Antigravity parse as valid JSON, point to `https://getreaderpod.app/v1/mcp`, and contain no `headers`, `Authorization`, `rp_live_`, or `<YOUR_API_TOKEN>`.
5. **Failure Paths**:
   - `CLERK_ISSUER` unset → `/.well-known/oauth-protected-resource*` returns `503` (never guesses or leaks an issuer); `/v1/mcp` fails closed with `401`/`503`.
   - Clerk JWKS endpoint unreachable / key rotation miss → fails closed with `401` after single refresh attempt.
   - Django Container unreachable during `/v1/mcp` owner admission → fails closed with `503` (never skips owner check).
   - Malformed/oversized JSON-RPC body on `/v1/mcp` → rejected (`400`/`413`) only after OAuth 2.1 auth succeeds.

---

## 6. Measurable Success Criteria

- Zero occurrences of `verifyPersonalApiToken`, `isPersonalApiTokenValue`, `extractPersonalApiToken`, `rp_live_`, `APIAndCLISettingsView`, `PersonalAPITokenDTO`, or `libraryCommand` in production Edge/Django/iOS code (only in negative rejection tests/guards).
- 100% of Edge unit/contract/property tests, Django pytest suite, Swift Core TSan tests, iOS unit/snapshot/UI accessibility checks, and `scripts/adr-governance-check.sh` pass with zero skipped or weakened checks.
- Live Clerk Change ID verification confirms RFC 9728 discovery + OAuth 2.1 PKCE login + all 7 MCP tools succeeding end-to-end on a scoped test account.
