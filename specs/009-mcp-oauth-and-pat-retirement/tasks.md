# Tasks: MCP OAuth 2.1 Only & Personal API Token / CLI Retirement

**Feature Spec**: [spec.md](spec.md) · **Plan**: [plan.md](plan.md) · **Verification**: [verification-plan.md](verification-plan.md)

## Phase 1 — SDD Specification, ADR & Contracts (Docs-Only PR)
- [x] T001 Audit all PAT (`rp_live_*`/`rp_pat_*`), CLI (`GET /v1/library`, `libraryCommand`), `/v1/integrations/tokens*`, `/v1/mcp`, `X-ReaderPod-Api-User-Id`, and iOS Profile settings touchpoints across `infra/`, `backend/`, `ios/`, `scripts/`, and `docs/testing/historical-properties.md`.
- [x] T002 Author `specs/009-mcp-oauth-and-pat-retirement/spec.md`, `plan.md`, `tasks.md`, `verification-plan.md`, and `contracts/mcp-oauth-and-pat-retirement.yaml`.
- [x] T003 Author issue-bound ADR in `docs/adr/ADR-0925-mcp-oauth-only-and-pat-retirement.md` (`#925`), register it in `docs/adr/README.md`, update `specs/ROADMAP.md`, and verify `bash scripts/adr-governance-check.sh` passes with 0 violations.

## Phase 2 — Edge Worker & Django Backend Implementation (PR A)
- [ ] T004 Create `infra/workers/mcp-oauth.ts` implementing RFC 9728 Protected Resource Metadata (`/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp`), canonical `MCP_RESOURCE_URL` resolution, RFC 9728 `WWW-Authenticate` builder, and strict `verifyMcpOAuthJwt` (`RS256` JWKS, `iss`, `aud`, `exp`, `nbf`, `sub`) (FR-006, FR-007, FR-008).
- [ ] T005 Extend `verifyClerkJWT` in `infra/workers/integrations.ts` with `requiredAudience`, `rejectExclusiveAudience`, and `requireConfiguredIssuer` options; delete all PAT storage/minting/verification helpers (`isPersonalApiTokenValue`, `extractPersonalApiToken`, `verifyPersonalApiToken`, `resolveAuthenticatedTokenOwner`, `handleListApiTokens`, `handleCreateApiToken`, `handleRevokeApiToken`, `readUserTokens`, `writeUserTokens`) and remove PAT mode from `handleForwardingInbox` (FR-001, FR-002, FR-008, FR-009).
- [ ] T006 Update `infra/workers/product-access.ts` and `infra/workers/index.ts`:
  - Route `/.well-known/oauth-protected-resource` and `/.well-known/oauth-protected-resource/v1/mcp` publicly via `handleOAuthProtectedResourceMetadata` (FR-006).
  - Route `/v1/mcp` through dedicated OAuth 2.1 + existing-owner admission gate (bypassing generic bare `WWW-Authenticate: Bearer`), forwarding internal tool subrequests to Django with `X-Worker-Secret` + `X-ReaderPod-Api-User-Id: <verified_oauth_sub>` and stripped OAuth `Authorization` header (FR-007, FR-008, FR-009, FR-010).
  - Enforce audience isolation on non-MCP `/v1/*` routes (`rejectExclusiveAudience: MCP_RESOURCE_URL`) (FR-009).
  - Remove `/v1/integrations/tokens*` from `isProductOperatorRequest`; return `401` unauthenticated, `404` (`API_TOKENS_RETIRED`) on authenticated `GET /v1/integrations/tokens` (preserving shipped iOS 1.0.0 account deletion), `410` (`API_TOKENS_RETIRED`) on authenticated `POST/DELETE /v1/integrations/tokens*`, and `410` (`CLI_API_RETIRED`) on authenticated `GET /v1/library` (FR-001, FR-002, FR-003).
- [ ] T007 Update `infra/workers/mcp-server.ts` and `infra/workers/folio-memory.ts` to remove all PAT branches and PAT scope checks, add `"2025-06-18"` to `MCP_SUPPORTED_PROTOCOL_VERSIONS`, and keep all 7 MCP tools and 3 MCP resources working cleanly under OAuth 2.1 (FR-001, FR-008, FR-010).
- [ ] T008 Update `infra/workers/legal-pages.ts` (`/support`) to replace `"personal API Access (REST API)"` with OAuth-backed AI agent (MCP) wording (FR-011).
- [ ] T009 Harden `backend/apps/accounts/auth.py` so `ClerkBearerAuth` explicitly rejects any `Bearer rp_live_*` or `Bearer rp_pat_*` token even when `X-Worker-Secret` + `X-ReaderPod-Api-User-Id` are present, while preserving internal Edge-verified subject forwarding for active owners (FR-004).
- [ ] T010 Update & expand Edge and Django test suites (`infra/workers/__tests__/mcp-server.test.mjs`, `integrations-emulate.test.mjs`, `folio-memory.test.mjs`, `ai-handlers.test.mjs`, `retired-integrations.test.mjs`, `bugfix-invariants.property.test.mjs`, `product-access.test.mjs`, `backend/apps/accounts/tests/test_api_token_auth.py`) and extend `scripts/contract-check.sh` with RFC 9728 & retired-PAT contract assertions.
- [ ] T011 Run full Edge TypeScript typecheck, Node test suite, `scripts/contract-check.sh`, Django `ruff` + `pytest`, and blind review before merge.

## Phase 3 — Live Clerk Production Activation (Separate Owner-Approved Change ID)
- [ ] T012 Under a separate explicit owner-approved Change ID, enable `aud_claim_enabled=true` (bound to `https://getreaderpod.app/v1/mcp`) and `client_id_metadata_documents_advertised` / DCR=`true` on Clerk Production instance `ins_3NUJH1sR5gQUqisOOfy2nduLlPG`.
- [ ] T013 Verify live `https://getreaderpod.app/.well-known/oauth-protected-resource/v1/mcp`, `https://clerk.getreaderpod.app/.well-known/oauth-authorization-server`, OAuth 2.1 + PKCE token issuance, and all 7 MCP tools on a scoped test account; record live evidence.

## Phase 4 — iOS / iPadOS OAuth-Only MCP Settings & PAT Removal (PR B)
- [ ] T014 Update `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/FolioMemoryModels.swift` (`MCPAgentConfigurationBuilder` OAuth-only JSON snippets, zero `headers`/`Authorization`/`tokenPlaceholder`), remove `libraryCommand` from `ReaderPodLinks.swift`, and remove `.apiTokens` from `AppNetworkErrorCategory.swift` (FR-011, FR-012).
- [ ] T015 Delete `ios/Apps/ReaderPodApp/Features/Profile/ProfileAPIAndCLISettingsView.swift`; add `ios/Apps/ReaderPodApp/Features/Profile/ProfileMCPSettingsView.swift` (`MCPAgentSettingsView`); update `ProfileConnectionsView.swift`, `ProfileSheetView.swift`, `IntegrationsService.swift`, `LiveServicesManager.swift`, `ReaderPodApp.swift`, `ios/project.yml`, `ios/ReaderPod.xcodeproj/project.pbxproj`, and `Localizable.xcstrings` across all 7 required locales (FR-011, FR-012).
- [ ] T016 Update `ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/FolioMemoryModelsTests.swift`, `ReaderPodLinksTests.swift`, `ios/Tests/FolioMemoryAndMCPTests.swift`, and `docs/testing/historical-properties.md` (`#764` entry), then run `python3 scripts/verify-regression-history.py --strict-labels`, `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`, `scripts/ios-architecture-guard.sh`, `scripts/verify-apple-gates.sh`, and `scripts/sim-capture.sh` with independent visual review.

## Phase 5 — Legacy R2 Token Store Cleanup (Separate Owner-Approved Change ID)
- [ ] T017 After Phase 2 is deployed and verified with zero reads/writes to `integrations/tokens/*` and `integrations/token-index/*`, obtain a separate owner-approved Change ID to purge legacy objects under those two R2 prefixes in `readerpod-content`.
