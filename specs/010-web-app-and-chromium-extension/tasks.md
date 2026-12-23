---
description: "Actionable, user-story-sliced implementation tasks for 010-web-app-and-chromium-extension"
---

# Tasks: First-Party Web App, Chromium MV3 Extension, Pure OAuth 2.0 PKCE & Open-Web/In-Article Highlighting

**Input**: Design documents from `/specs/010-web-app-and-chromium-extension/`, Constitution `v1.3.0`, Issue `#961`, `ADR-0019`, `ADR-0033`, `ADR-0047`, `ADR-0301`, `ADR-0307`
**Prerequisites**: Governance amendment and OpenAPI 3.1 contract committed before implementation; ready-to-file ADR draft in [`plan.md`](plan.md) bound to a GitHub Issue labeled `adr` before merge to `main`.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (disjoint files, no blocking dependencies)
- **[Story]**: Maps task to user story (`US1` Pure OAuth PKCE & Env Isolation, `US2` Chromium Auto-Save & `authorized_dom`, `US3` Open-Web `CSS.highlights`, `US4` First-Party ReaderPod Web App & In-Article Highlighting, `US5` Unified Highlight Persistence & Cross-Stack Compat)

---

## Phase 0: Governance, Research Finalization & Contracts

**Purpose**: Amend constitutional/governance boundaries, lock ReaderPod-original visual & browser-neutral copy standards, and freeze the OpenAPI 3.1 contract.

- [x] T001 Finalize Phase 1.5 research findings (factual open-web capability verification, original ReaderPod visual/UX synthesis explicitly rejecting single-app trade dress, dual-highlight-table unification, OAuth 2.0 PKCE + CF Workers Static Assets, Issue `#961` auth setup, and strict 3-environment isolation) in `specs/007-extended-sources-and-epub/research-chrome-extension.md`
- [x] T002 Amend `.specify/memory/constitution.md` (`v1.2.1` -> `v1.3.0`), `AGENTS.md` (§1), `docs/architecture/governance.md` (§1 & §2), `docs/adr/ADR-0307-signed-in-product-access.md`, `specs/ROADMAP.md`, and `specs/007-extended-sources-and-epub/contracts/extended-sources-api.yaml`
- [x] T003 Author and update Spec `010` artifacts (`spec.md`, `plan.md` with ready-to-file ADR draft, `data-model.md`, `contracts/web-extension-oauth-highlights-api.yaml` with `PATCH /items/{id}`, `"ReaderPod Browser Extension"` label, and Staging/Prod isolation, `tasks.md`) and verify `bash scripts/adr-governance-check.sh` passes with 0 violations
- [x] T004 Created GitHub Issue `#966` labeled `adr`, promoted the ADR to `docs/adr/ADR-0966-web-app-chromium-extension-oauth-and-highlights.md`, registered in `docs/adr/README.md`, and verified `bash scripts/adr-governance-check.sh` passes with 0 violations

**Checkpoint**: Governance aligned with 0 ADR violations; wire contracts frozen.

---

## Phase 1: Backend Schema, OAuth PKCE, Strict Env Isolation, Unified Highlights & iOS Core Compat (`US1`, `US2`, `US5`)

### Tests & Schema Checks
- [x] T005 [P] [US5] Add regression tests for `saved_via="browser_extension"` and `"newsletter_forwarding"` serialization across `GET/PATCH /v1/library/items*` in `backend/apps/extended/tests/` and unknown-value fallback `SavedVia` decoding in `ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/SavedViaContractTests.swift`
- [x] T006 [P] [US1] Add pytest coverage for Pure OAuth 2.0 PKCE (`authorize`, atomic `token` exchange, `S256` verification, code replay/expiry/tamper/origin rejection, `revoke`, `me`, scope enforcement, account erasure purge, AND strict Staging vs Production `redirect_uri` isolation with zero wildcards / zero cross-env leakage) in `backend/apps/extended/tests/test_extension_oauth_and_highlights.py`
- [x] T007 [P] [US2] Add pytest coverage for `/v1/extended/extensions/imports` (`url_only` + `authorized_dom` 2 MB cap / missing HTML `400` / stray `dom_html` ignored / `evaluate_extraction_policy` / `queue_order` / `SyncChangeLog` follow-up ready delta / dedup), `PATCH /v1/extended/extensions/items/{item_id}` (explicit `tags: []` & `note: ""` clearing, scope `403`, cross-tenant `404`), and `GET /v1/extended/extensions/lookup`
- [x] T008 [P] [US5] Add pytest coverage for unified `audio.Highlight` (`ADR-0047` + W3C `TextQuoteSelector` fields, `presentation_style` create/patch, optional `url` with `library_item_id`, `GET /highlights` `400 missing_filter`, `verify_text_quote_selector` anchoring, fail-closed unresolved web highlights, `SyncChangeLog` emission, `SyncCursor.Platform.WEB`, and `GET /v1/library/tags`)

### Implementation
- [x] T009 [US5] Add `BROWSER_EXTENSION` and `NEWSLETTER_FORWARDING` to `LibraryItem.SavedVia` (`backend/apps/library/models.py` + migration), `SavedViaLiteral` (`backend/apps/library/api.py`), and `SavedVia` in `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/Models.swift`
- [x] T010 [US1] Add `ExtensionOAuthCode` model (`backend/apps/extended/models.py` + migration), register purge in `_purge_extended_app_rows_if_present` (`backend/apps/sync/service.py`), enforce strict `READERPOD_ENVIRONMENT` callback isolation (`is_allowed_oauth_redirect_uri` — Staging vs Production, zero wildcards, zero cross-env), set default label `"ReaderPod Browser Extension"`, and implement `POST /oauth/authorize`, `POST /oauth/token`, `POST /oauth/revoke`, `GET /me`, and scope guards
- [x] T011 [US2] Wire `POST /v1/extended/extensions/imports` (supporting Edge `pre_extracted` payload, `ImportJob` / `html_to_canonical_markdown` local fallback, 2 MB cap, `state`, `queue_order`, `SyncChangeLog` follow-up ready delta, `Cache-Control: private, no-store`), `PATCH /v1/extended/extensions/items/{item_id}` (explicit `model_fields_set` replacement), and `GET /v1/extended/extensions/lookup`
- [x] T012 [US5] Extend `audio.Highlight` (`backend/apps/audio/models.py` + expand-contract migration) with `prefix_context`, `suffix_context`, `track`, `presentation_style`, `source_context`, `web_selector_json`; update `audio/api.py` & `service.py` with rich notebook metadata, `presentation_style` patch, and `SyncChangeLog` emission; add `SyncCursor.Platform.WEB` (`backend/apps/sync/`); implement `/v1/extended/extensions/highlights*` and `GET /v1/library/tags`

**Checkpoint**: `uv run python manage.py makemigrations --check --dry-run`, `uv run pytest apps/extended/ apps/library/ apps/audio/ apps/sync/ apps/accounts/`, `ruff check`, `contract-check.sh`, and `swift test --package-path ios/Packages/ReaderPodCore` all pass.

---

## Phase 2: Cloudflare Edge Gateway Hardening & Staging Isolation (`US1`, `US2`, `US3`, `US4`)

- [x] T013 [P] [US1] Add Worker tests in `infra/workers/__tests__/extension-oauth-gateway.test.mjs` covering strictly environment-isolated CORS (`staging` vs `production`, zero `*.workers.dev`, zero cross-env), `OPTIONS 204`, `PATCH /items/{id}` + extension-bearer vs Clerk `ADR-0307` admission boundaries, rate limiting, 2.5 MB body cap, non-overwritten `parsedBody.url`, `504 upstream_timeout`, and Zone C private Defuddle cache bypass; verify `staging-isolation.test.mjs` passes
- [x] T014 [US2] Implement strictly environment-isolated `resolveAllowedCorsOrigin` + `OPTIONS 204` before `isSignedProductRoute`, update `infra/workers/product-access.ts` (including `PATCH /items/{id}`), add `checkEdgeRateLimit` + `readBoundedBytes` (2.5 MB) + `Cache-Control: private, no-store` + `forwardDjangoWithTimeoutResponse` (`504 upstream_timeout`), and intercept `POST /v1/extended/extensions/imports` in `infra/workers/index.ts` for Edge Defuddle SSOT (`url_only` -> Zone A; `authorized_dom` -> Zone C private) without overwriting `parsedBody.url`

**Checkpoint**: `cd infra && npm run typecheck` and targeted + `staging-isolation` Worker suites pass 100%.

---

## Phase 3: First-Party ReaderPod Web App (`web/`) — Issue #961 Auth + Original ReaderPod Redesign (`US1`, `US4`)

- [x] T015 [P] [US4] Integrate Issue `#961` auth & Cloudflare hosting in `web/`: upgrade `@clerk/clerk-react` -> `@clerk/react@6.22.4` (Core 3), add `web/wrangler.staging.jsonc` (`readerpod-web-staging` -> `readerpod-staging`, `run_worker_first: ["/v1/*", "/oauth/*"]`), add `web/public/_headers` + `web/worker.ts` strict `/oauth/*` security headers, integrate `productAccount.ts` & `ProductAccountGate.tsx` wrapping both library routes and `/oauth/authorize`, enforce strict origin-matched Staging/Prod `redirect_uri` in `web/src/lib/oauth.ts`, and handle `GET /v1/library/tags` 404 gracefully
- [x] T016 [US4] Redesign `web/` with ReaderPod's own iOS/Figma tokens (`DesignTokens.swift`, `ReaderPodPalette` `#F3F3F5`/`#0B0B0D` canvas, `#FFFFFF`/`#1C1C1E` `rounded-2xl` cards, `#0052AD`/`#6BB8FF` `readableLink` accents) — zero Matter trade dress: build sticky 56px top navigation bar (`Discover`, `Feeds`, `Queue`, `Search` + `+ Save URL` + Theme + Account), Queue (`Unread | Read`, `Compact | Summary`, inline `Enter or paste a link`, dismissible browser-neutral `"Save from your browser"` tip + setup modal, UTC-stable dates, full Empty/Loading/Offline/Error states), and Search Library Directory (`Collections`, collapsible `Sources`, `Formats`, `Tags`)
- [x] T017 [US4] Build Editorial Web Reader (`/item/:id`) with sticky top reader bar + elevated `max-w-[740px]` paper card (`data-locator-id` + exact UTF-16 fidelity), multi-color ReaderPod Selection Pill (4 colors Yellow/Blue/Green/Pink + Underline + Note + Copy), `ADR-0047` 3-way highlight/underline/dotted-note styling, docked/responsive `Notebook` panel (Article Note FIRST, document-ordered highlights with overflow menu, `"Open Web"` badge, Markdown export, `"No Highlights Yet"` empty state), and global `/highlights` (including article-note-only items + paginated `listAllNotebookAnnotations()`)
- [x] T018 [US1] Ensure `/oauth/authorize` & `/oauth/callback` use 100% browser-neutral copy (`"ReaderPod Browser Extension"`, `"Save from your browser"`, neutral icon), wrap signed-in consent in `ProductAccountGate`, enforce strict same-environment callback validation, and maintain zero manual token UI
- [x] T019 [P] [US4] Pass Vitest suites (`productAccount`, `worker`, `oauth`, `utf16`, `highlightRenderer`, `api`, `NotebookDrawer`, `format`), confirm `PROD_BUNDLE_CLEAN` (0 `VITE_LOCAL_DEV_AUTH` in `dist/`) and 0 `/Users/` paths, and run Playwright screenshots across Desktop (`1440×900` Light & Dark) and Narrow (`430×900` Light)

**Checkpoint**: `cd web && npm run build && npm test` and Playwright Desktop + Narrow Light/Dark verification pass with 0 console/network errors.

---

## Phase 4: Chromium MV3 Extension (`extensions/readerpod-chromium/`) — Isolated Staging Build & ReaderPod Visual Alignment (`US1`, `US2`, `US3`)

- [x] T020 [P] [US1] Maintain least-privilege MV3 scaffold (WXT `0.21.5`, Preact `11.3.0`, Tailwind v4 Popup-only, `@wxt-dev/browser`/`storage`, `@webext-core/messaging`, `dompurify` Apache-2.0) and add isolated Staging build target (`WXT_STAGING_MODE=1` -> `npm run build:staging` -> `.output/chrome-mv3-staging/`, `"ReaderPod Staging"`, exact staging origins only; prod build `"ReaderPod"`, exact prod origins only; zero wildcards, zero cross-env origins, zero localhost in prod/staging)
- [x] T021 [US1] Implement stateless Background Service Worker (`TRUSTED_CONTEXTS` `chrome.storage.local` lock, top-level listeners, PKCE `S256` initiation + `onMessageExternal` constant-time `state`/origin check + `/oauth/token` + `/oauth/revoke` + `401` immediate wipe + `chrome.alarms` retry queue including `PATCH /items/{id}`) and minimal browser-neutral OAuth Sign-In Popup (zero manual token UI)
- [x] T022 [US2] Align Popup UI to ReaderPod grouped palette (`#F3F3F5`/`#0B0B0D` canvas, `#FFFFFF`/`#1C1C1E` `rounded-2xl` cards, `#0052AD`/`#6BB8FF` accents) and audit 100% of user-facing strings to be browser-neutral (`"ReaderPod"`, `"ReaderPod Browser Extension"`, `"Save from your browser"`); preserve instant auto-save, `PATCH /items/{id}` metadata replacement, explicit `authorized_dom` capture (≤ 2 MB UTF-8), context menus, `Alt+Shift+S`, and Shadow DOM toast
- [x] T023 [US3] Align open-web `CSS.highlights` & Shadow DOM highlight popover with ReaderPod's 4 `ADR-0047` colors (`yellow`, `blue`, `green`, `pink`), dotted underline (`text-decoration-style: dotted`) when a note is attached, and 4 color picker dots inside the Shadow DOM note/copy/delete popover, preserving non-intrusive default trigger and W3C `TextQuoteSelector` revisit restoration
- [x] T024 [P] [US1] Extend `scripts/verify-manifest.mjs` to validate BOTH prod and staging manifests (strict env isolation, zero wildcards, zero `eval`/RHC, zero manual token UI, zero Chrome-only user copy, < 200 KB gzipped bundle); pass Vitest unit tests and Playwright real Chromium MV3 E2E (`channel: 'chromium'`) with refreshed screenshots

**Checkpoint**: `npm run build && npm run build:staging && npm run typecheck && npm test && npm run verify:manifest && npm run test:e2e` all pass.

---

## Phase 5: Supply-Chain Gate, Legal Readiness, Hosted Staging & Live Acceptance

- [x] T025 [US5] Extend `scripts/supply-chain-and-release-guard.sh` to scan `web/package-lock.json` and `extensions/readerpod-chromium/package-lock.json` with fail-closed `is_prohibited_spdx_copyleft` enforcement
- [x] T026 Updated `infra/workers/legal-pages.ts` (`/privacy`, `/terms`, `/support`) with ReaderPod Web App & Chromium Browser Extension Chrome Web Store Limited Use disclosures and aligned `infra/workers/__tests__/legal-pages.test.mjs`
- [ ] T027 Run final independent blind review `PASS` across all changed tracks (`specs/`, `backend/`, `infra/`, `ios/`, `web/`, `extensions/readerpod-chromium/`, `scripts/`) verifying clean `git diff`, restored `Package.resolved` (`spm=12`), passing CI gates, and verified Desktop + Narrow Light/Dark Web App + Extension screenshots
- [x] T028 **Hosted Staging Deployment & Live Brave + iOS Dev Acceptance**: Applied all 4 expand-contract migrations to isolated PlanetScale `staging` (`11y9icfa49xj`), deployed `readerpod-staging` (`50fdf5cf-def9-472b-8d26-2ed2bae8dd3f` + container `@sha256:c4f889ea7b8d...`) and `readerpod-web-staging` (`eee0eb11-2c63-4086-aed3-cd11d40677e0`), verified live fail-closed forged-token `401` pre-check and live `POST /v1/extended/extensions/imports` (`url_only` `200` + Zone C `authorized_dom` `201`), live CORS/OAuth header isolation (`204` exact staging, `403` prod & wildcard), executed real Brave (`159.1.101.63`) + `.output/chrome-mv3-staging/` OAuth PKCE `S256` + `GET /v1/library/tags -> 200` + `PATCH /items` + blue dotted highlight + saved-article popup + true Light Queue & Dark Search -> live hosted Staging Web Reader & `ReaderPod Dev` iPhone 18 Pro Simulator (`staging-live`, `bilingual` synced), and verified `app.readerpod.ios.dev` clean launch on physical iPhone (production deploys & DB writes remain strictly gated outside this PR)

## #1015
- [ ] Validate production provider prerequisites, recurring price mapping, and paid-only RevenueCat recognition.
- [ ] Exercise the staged Clerk → Worker → Stripe → RevenueCat → ReaderPod lifecycle (paid, unpaid, renewal, cancel, refund, wrong account, Apple and test separation).
- [ ] Record independent exact-head verification and publish through normal release controls; keep live checkout closed until lifecycle evidence is accepted.
