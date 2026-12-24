# Implementation Plan: First-Party Web App, Chromium MV3 Extension, Pure OAuth 2.0 PKCE & Open-Web/In-Article Highlighting

**Branch**: `010-web-app-and-chromium-extension` | **Date**: 2026-12-22 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification [`specs/010-web-app-and-chromium-extension/spec.md`](spec.md), Constitution `v1.3.0`, Issue `#961` Staging acceptance contract, Phase 1 + Phase 1.5 research [`specs/007-extended-sources-and-epub/research-chrome-extension.md`](../007-extended-sources-and-epub/research-chrome-extension.md), and accepted ADRs (`0001`–`0006`, `ADR-0013`, `ADR-0019`, `ADR-0033`, `ADR-0047`, `ADR-0301`, `ADR-0307`).

---

## 1. Summary

Deliver ReaderPod's first-party desktop companion ecosystem across five tightly aligned workstreams while upholding Cloudflare-first / Zero AWS, Zone A/B/C tenant isolation, `ADR-0019` / `ADR-0033` `markdown_v1` SSOT, `ADR-0047` exact UTF-16 highlight anchoring, strict 3-environment Staging/Production isolation, original ReaderPod visual identity (zero single-app trade dress), browser-neutral copy, and 100% permissive OSS licensing:

1. **Governance & Contracts**: Formal Constitution MINOR amendment (`v1.2.1` -> `v1.3.0`), `AGENTS.md` §1, `docs/architecture/governance.md` §1 & §2, `ADR-0307` 2026-12-22 amendment, `specs/ROADMAP.md`, reconciled `specs/007` OpenAPI prefix, and authoritative Spec `010` OpenAPI 3.1 contract ([`contracts/web-extension-oauth-highlights-api.yaml`](contracts/web-extension-oauth-highlights-api.yaml)).
2. **Backend (`backend/`) & iOS Core Compat (`ios/Packages/ReaderPodCore/`)**: Fix `saved_via="browser_extension"` / `"newsletter_forwarding"` across Django and Swift `ReaderPodCore`; add RFC 7636 `ExtensionOAuthCode` + pure OAuth 2.0 PKCE (`S256`) endpoints with strict `READERPOD_ENVIRONMENT` callback isolation (zero wildcards, zero cross-env) and default label `"ReaderPod Browser Extension"`; wire real `ADR-0019`/`ADR-0033` extraction, `PATCH /items/{id}` explicit metadata replacement, and `lookup`; unify highlights on `audio.Highlight` (`library_annotation`) with `ADR-0047` + W3C `TextQuoteSelector` + `presentation_style` + `SyncChangeLog` + `SyncCursor.Platform.WEB`; add `GET /v1/library/tags`.
3. **Cloudflare Edge Gateway (`infra/workers/`)**: Add strictly environment-isolated origin-allowlisted CORS (`staging` vs `production`, zero `*.workers.dev` wildcards, zero cross-env) + `OPTIONS 204` before `isSignedProductRoute`; route extension-bearer and PKCE endpoints safely alongside strict Clerk `ADR-0307` admission; enforce edge rate limits, 2.5 MB bounded body reads, `504 upstream_timeout` handling, and `Cache-Control: private, no-store`; intercept `POST /v1/extended/extensions/imports` for Edge Defuddle SSOT (`url_only` -> Zone A; `authorized_dom` -> Zone C private bypassing Zone A cache) without overwriting `parsedBody.url`.
4. **First-Party ReaderPod Web App (`web/`)**: Vite 6 + React 19 + TypeScript + Tailwind CSS v4 + `@clerk/react@6.22.4` (Core 3) + explicit `ProductAccountGate` (`GET /v1/users/me/onboarding` + `POST /v1/users/session/initialize`) deployed via Cloudflare Workers Static Assets (`web/wrangler.jsonc` for Production `app.getreaderpod.app` -> `readerpod-edge-gateway`; `web/wrangler.staging.jsonc` for Staging `readerpod-web-staging.orvilo-preview.workers.dev` -> `readerpod-staging`; `run_worker_first: ["/v1/*", "/oauth/*"]` + `web/public/_headers`). Visuals & copy derive directly from ReaderPod's own iOS/Figma tokens (`DesignTokens.swift`, `ReaderPodPalette`, `LibrarySearchView`, `QueueListView`, `NotebookView`, `ADR-0047`) synthesized with diverse non-Matter web patterns (**Pocket** sticky top nav & inline URL bar, **Craft** paper surface on `#F3F3F5`/`#0B0B0D` canvas, **Substack** sticky top reader bar, **Superhuman Docs** multi-color selection pill, **Notion** clean callouts) — zero single-app trade dress, 100% browser-neutral copy (`"Save from your browser"`, `"ReaderPod Browser Extension"`).
5. **Chromium MV3 Extension (`extensions/readerpod-chromium/`)**: WXT `0.21.5` + Preact `11.3.0` + Tailwind v4 (Popup HTML only) + `@wxt-dev/browser`/`storage` + `@webext-core/messaging` + `DOMPurify` (Apache-2.0) targeting Chromium (`Chrome`, `Brave`, `Edge`, `Arc`); isolated Production (`npm run build` -> `.output/chrome-mv3/`) and Staging (`WXT_STAGING_MODE=1` -> `npm run build:staging` -> `.output/chrome-mv3-staging/`) builds with zero cross-environment origins or wildcards; least-privilege manifest, `TRUSTED_CONTEXTS` token isolation, pure OAuth 2.0 PKCE auth, browser-neutral ReaderPod-styled popup + explicit `authorized_dom` capture, and non-intrusive open-web 4-color + dotted-note `CSS.highlights` + W3C `TextQuoteSelector` re-anchoring.

---

## 2. Architecture Topology

```mermaid
flowchart LR
    WebPage["Open Webpage Tab<br/>(activeTab / optional_host_permissions)"]
    ExtCS["Extension Content Scripts<br/>4-Color ADR-0047 CSS.highlights<br/>W3C Selector / DOMPurify (<=2MB)"]
    ExtPopup["WXT + Preact Popup<br/>ReaderPod Grouped Cards<br/>Auto-Save / Tags / Note / Mode"]
    ExtSW["MV3 Service Worker<br/>Stateless + TRUSTED_CONTEXTS<br/>PKCE S256 + Alarms Queue"]
    WebWorker["Cloudflare Web Worker<br/>Prod: app.getreaderpod.app<br/>Staging: readerpod-web-staging...<br/>Static Assets + /oauth/* Headers"]
    EdgeGW["Cloudflare Edge Gateway<br/>Env-Isolated CORS / Rate Limit<br/>ADR-0307 Gate / Defuddle SSOT"]
    Django["Django Ninja Backend<br/>ProductAccountGate / OAuth PKCE<br/>Extensions / Audio / Library / Sync"]
    PG["PlanetScale Postgres<br/>library_annotation (Unified)<br/>ExtensionOAuthCode / SyncChangeLog"]
    R2A["R2 Zone A<br/>Public markdown_v1"]
    R2C["R2 Zone C<br/>private/user_id markdown_v1"]
    iOS["iPhone & iPad Native App<br/>ReaderPodCore + ADR-0047 TextKit 2"]

    WebPage <-->|"Zero-DOM CSS.highlights<br/>or Explicit authorized_dom"| ExtCS
    ExtCS <-->|"typed messaging"| ExtSW
    ExtPopup <-->|"typed messaging"| ExtSW
    WebWorker -.->|"externally_connectable (Env-Pinned)<br/>/oauth/callback {code, state}"| ExtSW
    WebWorker -->|"Service Binding API_GATEWAY<br/>Same-Origin /v1/*"| EdgeGW
    ExtSW -->|"HTTPS Bearer rp_ext_*<br/>Env-Isolated CORS /v1/extended/extensions/*"| EdgeGW
    EdgeGW -->|"url_only Defuddle"| R2A
    EdgeGW -->|"authorized_dom Defuddle<br/>(Skip Zone A Cache)"| R2C
    EdgeGW --> Django
    Django --> PG
    Django <-->|"SyncChangeLog + /v1/sync/pull"| iOS
```

---

## 3. Technical Context

| Dimension | Selection | License / Governance Note |
| :--- | :--- | :--- |
| **Web App (`web/`)** | Vite 6+, React 19, TypeScript, Tailwind CSS v4 (`@tailwindcss/vite`), `react-router-dom`, `lucide-react`, **`@clerk/react@6.22.4`** (Core 3), `ProductAccountGate` (`#961`), Vitest, Playwright | 100% permissive (MIT / ISC / Apache-2.0 / BSD); deployed via Cloudflare Workers Static Assets (`web/wrangler.jsonc` prod & `web/wrangler.staging.jsonc` staging, `run_worker_first: ["/v1/*", "/oauth/*"]`, `web/public/_headers`); zero AWS; visuals derived from ReaderPod iOS/Figma tokens + diverse web patterns (zero single-app trade dress) |
| **Chromium Extension (`extensions/readerpod-chromium/`)** | WXT (`0.21.5`), Preact (`11.3.0`), `@preact/preset-vite`, Tailwind CSS v4 (**Popup HTML only**), `@wxt-dev/browser`, `@wxt-dev/storage`, `@webext-core/messaging`, `dompurify` (`3.5.2`, **Apache-2.0**), Vitest + `WxtVitest` + `@webext-core/fake-browser` + `happy-dom`, Playwright (`channel: 'chromium'`) | 100% permissive; isolated prod (`npm run build`) and staging (`WXT_STAGING_MODE=1` -> `npm run build:staging`) targets with zero wildcards/cross-env origins; browser-neutral copy (`"ReaderPod Browser Extension"`, `"Save from your browser"`); 4-color `ADR-0047` + dotted-underline `CSS.highlights` |
| **Backend (`backend/`)** | Python 3.12+ / Django 5.x / Django Ninja (Pydantic v2) / PlanetScale for Postgres | Expand-contract migrations; `READERPOD_ENVIRONMENT` strict OAuth redirect isolation; existing `verify_text_quote_selector` (`backend/apps/extraction/markdown_content.py`); unified `audio.Highlight` (`library_annotation`) |
| **Edge Gateway (`infra/workers/`)** | Cloudflare Workers TypeScript (`defuddle@0.19.13` + `@mozilla/readability@0.6.0`), Service Binding from prod/staging Web Workers | Enforces `ADR-0019`, `ADR-0033`, `ADR-0301`, `ADR-0307`; strictly environment-isolated CORS + `OPTIONS 204`; 2.5 MB bounded body; `504 upstream_timeout`; rate limiting |
| **Apple Core (`ios/Packages/ReaderPodCore/`)** | Swift 6 strict concurrency (`complete`), `SavedVia` enum extension + unknown-value fallback | Preserves `ADR-0047` UTF-16 highlight anchor compatibility and prevents Codable decode crashes |
| **Supply-Chain Guard (`scripts/`)** | `scripts/supply-chain-and-release-guard.sh` extended to `web/package-lock.json` and `extensions/readerpod-chromium/package-lock.json` | Fail-closed SPDX scan banning GPL / AGPL / LGPL / SSPL |

---

## 4. Constitution Check

*GATE: Verified against Constitution `v1.3.0` (2026-12-22).*

| Principle | Status | Evidence / Alignment |
| :--- | :--- | :--- |
| **I. Personal Library, Discover IA & Native Apple** | PASS | Web App preserves the exact 4 primary entrypoints (`Discover`, `Feeds`, `Queue`, `Search`) in a browser-native sticky top bar, places secondary Collections/Sources/Formats/Tags inside the Search Library Directory (`LibrarySearchView` alignment), keeps wire states `inbox`/`queue`/`archive` backward-compatible, and inherits ReaderPod's own iOS/Figma design tokens cleanly. |
| **II. Focused Platform Scope & Consistent Semantics** | PASS | Constitution `v1.3.0` formally authorizes first-party Web App + Chromium MV3 extension (pure OAuth 2.0 PKCE + open-web highlighting) while deferring Safari/Firefox/macOS and keeping cross-platform mobile frameworks prohibited. Browser-neutral copy covers Chrome, Brave, Edge, and Arc cleanly. |
| **III. Stable Locator, Cross-Lang & Transcript Integrity** | PASS | Web Reader renders canonical `markdown_v1` `blocks[]` with `data-locator-id` and UTF-16 offsets matching `ADR-0047` 3-way highlight/underline/dotted-note semantics; open-web highlights anchor via W3C `TextQuoteSelector` (`verify_text_quote_selector`) and degrade fail-closed to Notebook without whole-paragraph expansion. |
| **IV. Privacy, Copyright, Security & Tenant Isolation** | PASS | `authorized_dom` requires explicit user action, sanitizes via `DOMPurify` (≤ 2 MB), skips Zone A R2 cache, and isolates strictly in Zone C; `ADR-0307` admission + Issue `#961` `ProductAccountGate` enforced across library & OAuth consent; strict Staging/Prod callback & CORS isolation (zero wildcards, zero cross-env); PKCE S256 + `TRUSTED_CONTEXTS` + `/oauth/*` clickjacking/no-store headers + full account erasure. |
| **V. Offline, Parsing Quality, A11y & Honest Metrics** | PASS | Extension offline retry queue (`import`, `item_update`, `highlight`) persists across MV3 SW restarts with stable `Idempotency-Key`; Light/Dark mode across Desktop (`1440×900`) and Narrow (`430×900`) viewports; honest `/v1/library/tags` 404 fallback on older Staging; zero unsolicited selection popovers; real Playwright E2E and Vitest/pytest coverage. |
| **VI. Decided Stack vs. Candidates (CF-First, Zero AWS)** | PASS | Web App hosted on Cloudflare Workers Static Assets (isolated prod & staging workers) with Service Bindings to respective Edge Gateways; zero AWS; 100% permissive OSS lockfiles verified by CI Gate C. |

---

## 5. Project Structure

### Documentation (this feature)

```text
specs/010-web-app-and-chromium-extension/
├── spec.md                                           # Feature specification (3-Env Matrix, US1-US5, FR-001..FR-012)
├── plan.md                                           # This file (includes ready-to-file ADR draft)
├── data-model.md                                     # Postgres expand-contract, W3C selector, ProductAccountGate, extension storage, Swift compat
├── contracts/
│   └── web-extension-oauth-highlights-api.yaml       # Authoritative OpenAPI 3.1 contract (13 paths / 17 operations)
└── tasks.md                                          # Phased, user-story-sliced actionable tasks
```

### Target Source Code Layout

```text
web/                                                  # First-party ReaderPod Web App (Prod + Staging)
├── wrangler.jsonc                                    # Prod CF Workers Static Assets (app.getreaderpod.app -> readerpod-edge-gateway)
├── wrangler.staging.jsonc                            # Staging CF Workers Static Assets (readerpod-web-staging -> readerpod-staging)
├── worker.ts                                         # Same-origin /v1/* proxy + strict /oauth/* security headers
├── public/_headers                                   # Defense-in-depth static security headers for /* and /oauth/*
├── package.json / package-lock.json                  # 100% permissive OSS (Vite 6, React 19, Tailwind v4, @clerk/react@6.22.4)
├── scripts/verify-screenshots.mjs                    # Playwright desktop (1440x900) + narrow (430x900) Light/Dark capture (os.tmpdir() default)
├── src/
│   ├── lib/
│   │   ├── auth.tsx                                  # @clerk/react@6.22.4 provider + DEV-only local preview harness
│   │   ├── productAccount.ts                         # Issue #961 GET /v1/users/me/onboarding + POST /v1/users/session/initialize verifier
│   │   ├── ProductAccountGate.tsx                    # Explicit account setup gate wrapping library routes & /oauth/authorize
│   │   ├── oauth.ts                                  # Strict origin-matched PKCE query & callback validator (zero wildcards, zero cross-env)
│   │   ├── api.ts                                    # Typed /v1/* client + paginated listAllNotebookAnnotations() + tags 404 fallback
│   │   └── format.ts                                 # UTC-stable publish date/year formatters
│   ├── components/                                   # Sticky 56px top AppShell, LibraryRowView, Save URL modal, Browser Setup Guide modal
│   ├── reader/                                       # Sticky reader bar, 740px paper card, UTF-16 offset engine, 4-color Selection Pill, docked Notebook
│   ├── pages/                                        # Queue/Feeds/Discover/Search (Library Directory)/Favorites/Highlights/Archive/Reader/OAuthAuthorize/OAuthCallback
│   └── __tests__/                                    # Vitest suites (productAccount, worker, oauth, utf16, highlightRenderer, api, NotebookDrawer, format)

extensions/readerpod-chromium/                        # Chromium-only MV3 Extension (Chrome, Brave, Edge, Arc)
├── wxt.config.ts                                     # Isolated prod / WXT_STAGING_MODE=1 / WXT_TEST_MODE=1 MV3 manifests
├── package.json / package-lock.json                  # 100% permissive OSS (WXT, Preact, DOMPurify Apache-2.0)
├── entrypoints/
│   ├── background.ts                                 # Stateless SW: TRUSTED_CONTEXTS, PKCE OAuth, API fetches, PATCH /items, contextMenus, alarms queue
│   ├── popup/                                        # Preact + Tailwind v4 Popup (ReaderPod grouped cards, browser-neutral copy)
│   └── content/                                      # On-demand DOM capture + 4-color ADR-0047 CSS.highlights + Shadow DOM toast/popover (pure px CSS)
├── lib/                                              # Env config, PKCE S256, URL normalization, restricted URL guard, DOM cleaner, W3C re-anchoring
├── scripts/verify-manifest.mjs                       # Static prod + staging manifest/isolation/CSP/bundle-size/zero-manual-token/browser-neutral gate
└── tests/                                            # Vitest unit tests + Playwright Chromium MV3 E2E

backend/apps/
├── library/                                          # SavedVia migration + GET /v1/library/tags + PreextractedContentSchema canonical_url
├── extended/                                         # ExtensionOAuthCode model, env-isolated OAuth PKCE, fixed imports + PATCH /items + lookup + highlights
├── audio/                                            # Unified Highlight migration (ADR-0047 + W3C + presentation_style) + SyncChangeLog + notebook metadata
└── sync/                                             # SyncCursor.Platform.WEB + ExtensionOAuthCode account erasure purge

infra/workers/                                        # Env-isolated CORS/OPTIONS, product-access boundaries, rate limits, 504 timeouts, Edge SSOT import intercept
ios/Packages/ReaderPodCore/                           # SavedVia enum (.browserExtension, .newsletterForwarding + unknown fallback) + tests
scripts/supply-chain-and-release-guard.sh             # Extended SPDX copyleft lockfile scan for web/ and extensions/readerpod-chromium/
```

---

## 6. Bound Architecture Decision Record (`ADR-0966`)

> **Status**: Promoted and bound 1:1 to GitHub Issue `#966` (`adr` label) at [`docs/adr/ADR-0966-web-app-chromium-extension-oauth-and-highlights.md`](../../docs/adr/ADR-0966-web-app-chromium-extension-oauth-and-highlights.md) and indexed in [`docs/adr/README.md`](../../docs/adr/README.md). Below is the canonical summary retained for quick plan traceability.

```markdown
# ADR-<NNNN>: First-Party Web App (Cloudflare Workers Static Assets), Chromium MV3 Extension, Pure OAuth 2.0 PKCE, Strict Environment Isolation, and Unified Cross-Surface Highlighting

- **Status**: Proposed (Ready to Accept upon Issue `#<ISSUE>` binding and local E2E sign-off)
- **Date**: 2026-12-22
- **Related Issue**: `#<ISSUE>` (linked with `#961`, `#307`, `#47`, `#33`, `#19`)
- **Owners**: Web Platform (`web/`), Browser Extensions (`extensions/readerpod-chromium/`), Backend (`backend/`), Edge Gateway (`infra/workers/`), iOS Core (`ios/Packages/ReaderPodCore/`)
- **Updates**: [Constitution v1.3.0](../../.specify/memory/constitution.md), [ADR-0307](ADR-0307-signed-in-product-access.md), [ADR-0047](ADR-0047-native-textkit2-highlights-and-uifindinteraction.md)

## Context

Phase 1, Phase 1.5 research (`specs/007-extended-sources-and-epub/research-chrome-extension.md`), and Issue `#961` Staging acceptance established five engineering and legal constraints:
1. ReaderPod needs a first-party Web App and Chromium browser extension supporting desktop capture, distraction-free `markdown_v1` reading, and non-intrusive open-web + in-article highlighting, while **strictly avoiding single-app trade-dress imitation** and **Chrome-only user copy** (since Chrome, Brave, Edge, and Arc are equally supported).
2. ReaderPod's backend had two disconnected Postgres highlight tables (`library_annotation` in `apps/audio` vs `sync_highlight` in `apps/sync`), neither synced with iOS's `ADR-0047` UTF-16 anchor schema, plus a `saved_via="browser_extension"` serialization crash across Django and iOS.
3. Session-cookie extension authentication breaks under browser partitioning and demands broad permissions, while manual API token paste degrades UX and increases credential exposure. Clerk Core 3 (`@clerk/react@6.22.4`) also requires an explicit `ProductAccountGate` so newly authenticated Clerk sessions complete `POST /v1/users/session/initialize` cleanly before accessing product data or OAuth consent.
4. Staging and Production deployments MUST be strictly isolated across Web Workers, Extension builds, Edge CORS, and Django OAuth `redirect_uri` validation with **zero `*.workers.dev` wildcards** and **zero cross-environment bindings**.
5. ReaderPod's Cloudflare-first / Zero AWS policy and fail-closed copyleft supply-chain gate (`scripts/supply-chain-and-release-guard.sh`) require Cloudflare Workers Static Assets hosting and 100% permissive OSS dependencies (no GPL/AGPL/LGPL/SSPL).

## Decision

1. **First-Party Web App Hosting & Environment Isolation**: Deploy `web/` via **Cloudflare Workers Static Assets** as two strictly isolated Workers:
   - Production: `readerpod-web` (`web/wrangler.jsonc`) on `https://app.getreaderpod.app` -> Service Binding `API_GATEWAY` to `readerpod-edge-gateway`.
   - Staging: `readerpod-web-staging` (`web/wrangler.staging.jsonc`) on `https://readerpod-web-staging.orvilo-preview.workers.dev` -> Service Binding `API_GATEWAY` to `readerpod-staging`.
   Both configure `run_worker_first: ["/v1/*", "/oauth/*"]` and `web/public/_headers` so `/oauth/authorize` and `/oauth/callback` unconditionally emit `X-Frame-Options: DENY`, `Content-Security-Policy: frame-ancestors 'none'`, `Cache-Control: no-store`, and `Referrer-Policy: no-referrer`.
2. **Original ReaderPod Visual System & Browser-Neutral Copy**: Derive all Web App and Extension visuals directly from ReaderPod's own iOS/Figma design tokens (`DesignTokens.swift`, `ReaderPodPalette`, `LibrarySearchView`, `QueueListView`, `NotebookView`, `TextKit2SelectionMenuBuilder` `ADR-0047`) synthesized with diverse non-Matter web patterns (sticky top navigation bar, grouped `#F3F3F5`/`#0B0B0D` canvas + `#FFFFFF`/`#1C1C1E` `rounded-2xl` paper surfaces, sticky top reader bar, 4-color + underline + dotted-note selection pill). Mandate browser-neutral copy (`"Save from your browser"`, `"ReaderPod Browser Extension"`) everywhere.
3. **Issue #961 Auth (`@clerk/react@6.22.4` + `ProductAccountGate`) & Pure OAuth 2.0 + PKCE (`S256`)**: Wrap all authenticated Web App library routes AND `/oauth/authorize` with `ProductAccountGate` (`GET /v1/users/me/onboarding` + explicit `POST /v1/users/session/initialize` verifying `private, no-store`, `Vary: Authorization`, `{policy: "readerpod-account-v1", ready: true}`). Build `extensions/readerpod-chromium/` with WXT + Preact + `DOMPurify` (Apache-2.0) + native 4-color `CSS.highlights` with isolated Production (`npm run build`) and Staging (`WXT_STAGING_MODE=1` -> `npm run build:staging`) manifests, zero wildcards, zero cross-environment origins, `TRUSTED_CONTEXTS` storage lock, and pure RFC 7636 PKCE (`S256`) OAuth issuing scoped revocable `BrowserExtensionToken` (`rp_ext_*`, scopes `import:write`, `highlights:read`, `highlights:write`). Prohibit manual API token paste UI across Web and extension surfaces.
4. **Edge Defuddle SSOT, Explicit Metadata Replacement & Strict Environment CORS**: Intercept `POST /v1/extended/extensions/imports` in `infra/workers/index.ts` for Edge Defuddle (`url_only` -> Zone A; `authorized_dom` -> Zone C private skipping Zone A R2 cache, ≤ 2 MB UTF-8) without overwriting `parsedBody.url`, wrapping container calls in `504 upstream_timeout`. Add dedicated `PATCH /v1/extended/extensions/items/{item_id}` for explicit tag/note/state replacement without origin re-fetch. Enforce strict `READERPOD_ENVIRONMENT` isolation on Django `is_allowed_oauth_redirect_uri` and Edge `resolveAllowedCorsOrigin` (zero wildcards, zero cross-environment allowance).
5. **Unified Canonical Highlight Model (`library_annotation`) & Permissive Supply Chain**: Designate `audio.Highlight` (`library_annotation`) as the single canonical Postgres highlight table extended with `ADR-0047` + W3C fields (`prefix_context`, `suffix_context`, `track`, `presentation_style`, `source_context`, `web_selector_json`), fail-closed blank locators for unresolved web highlights, `verify_text_quote_selector` projection, `SyncChangeLog` emission, and `SyncCursor.Platform.WEB`. Scan `web/package-lock.json` and `extensions/readerpod-chromium/package-lock.json` fail-closed in `scripts/supply-chain-and-release-guard.sh` (MIT / Apache-2.0 / BSD / ISC only).

## Consequences

- **Positive**: Original ReaderPod visual identity across iOS/iPadOS, Web App, and Chromium browsers; airtight Staging/Production isolation with zero wildcards; seamless Clerk Core 3 + `ProductAccountGate` + Pure PKCE OAuth onboarding; zero DOM mutation on open-web highlights; zero AWS infrastructure.
- **Trade-offs**: Open-web revisit highlight restoration requires user opt-in to `optional_host_permissions`; Safari and Firefox require a follow-up spec after Chromium ships; Production and Staging require separate extension build artifacts (`npm run build` vs `npm run build:staging`).
- **Permanent CI / Test Guards**:
  - `scripts/supply-chain-and-release-guard.sh` scans `web/package-lock.json` and `extensions/readerpod-chromium/package-lock.json` fail-closed.
  - `extensions/readerpod-chromium` `npm run verify:manifest` guards BOTH prod and staging manifests (MV3, exact isolated origins, zero wildcards, zero `eval`/RHC, zero manual token paste UI, zero Chrome-only user copy, < 200 KB gzipped bundle).
  - Django `pytest`, Edge Worker tests (including `staging-isolation.test.mjs`), `ReaderPodCore` Swift tests, `web/` Vitest (`productAccount`, `worker`, `oauth`, `utf16`, `highlightRenderer`, `api`, `NotebookDrawer`, `format`) + Playwright Desktop/Narrow Light/Dark checks, and Chromium MV3 Playwright E2E permanently guard every regression class.
```

---

## 7. Verification & Acceptance Strategy

1. **Governance & Contracts**: `bash scripts/adr-governance-check.sh` (0 violations); YAML + `$ref` + operation validation of `specs/010-web-app-and-chromium-extension/contracts/web-extension-oauth-highlights-api.yaml` (13 paths / 17 operations) and `specs/007-extended-sources-and-epub/contracts/extended-sources-api.yaml`; `scripts/supply-chain-and-release-guard.sh` (0 copyleft violations).
2. **Backend & iOS Core**: `cd backend && uv run python manage.py makemigrations --check --dry-run && uv run pytest apps/extended/ apps/library/ apps/audio/ apps/sync/ apps/accounts/` (including strict Staging vs Production `redirect_uri` positive/negative tests) + `ruff check` + `python3 scripts/django-migration-safety-guard.py` + `bash scripts/contract-check.sh`; `swift test --package-path ios/Packages/ReaderPodCore`.
3. **Cloudflare Edge Gateway**: `cd infra && npm run typecheck && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/extension-oauth-gateway.test.mjs workers/__tests__/product-access.test.mjs workers/__tests__/import-ssot.test.mjs workers/__tests__/legal-pages.test.mjs workers/__tests__/architecture-guard.test.mjs workers/__tests__/staging-isolation.test.mjs`.
4. **Web App (`web/`)**: `cd web && npm run build && npm test` (including `productAccount.test.ts`, `worker.test.ts`, strict staging/prod `oauth.test.tsx`, `PROD_BUNDLE_CLEAN`, 0 `/Users/` paths) + Playwright verification across Desktop (`1440×900`, Light & Dark) and Narrow (`430×900`, Light) covering Queue, Search Library Directory, Editorial Reader with 4-color + dotted-note highlights & multi-color Selection Pill, docked Notebook card, Highlights (including article-note-only item), and browser-neutral `/oauth/authorize` consent page.
5. **Chromium Extension (`extensions/readerpod-chromium/`)**: `npm run build && npm run build:staging && npm run typecheck && npm test && npm run verify:manifest && npm run test:e2e` (real Chromium MV3 `launchPersistentContext`, `channel: 'chromium'`).

## #1015 Web membership
Use exact-origin, environment-specific Workers and restricted Stripe credentials. Keep prices in the Stripe catalog. Send the canonical Clerk identity attested by the existing Gateway RevenueCat V2 read as both Stripe metadata fields. Rely on the exact RevenueCat Stripe app's paid-invoice recognition and new-purchase metadata setting, verified before exposure. Do not implement a redirect-based receipt/grant or a standard Stripe Tax fallback. See the billing acceptance runbook and ADR-1015 for release constraints.

## #1054 Web acquisition measurement

Use the existing homepage CTA, Web environment, signed-in product-account receipt and PostHog project. The CTA supplies a fixed marker; the Web app reduces it and the referrer to a known source bucket before capture. The product-account transaction supplies a positive creation-only header that Edge forwards only after validating its existing private, no-store receipt. The app emits activation only after the normal readiness check passes. The header is additive; old Edge/Backend/Web combinations degrade to no activation measurement rather than changing auth actions or inventing a signup.

The PostHog transport omits credentials and referrer and sends two fixed events only after the reader's affirmative Web preference. An unavailable token or telemetry failure does not block product use. For reporting, build the funnel using `web_app_landed` and `web_account_activated`, filtered to `platform=web` and optionally `entry=website_home`. Do not infer raw CTA clicks or count existing sign-ins. Do not enable or use automatic captures to widen this funnel.

Verification: replay authorized, first and repeated account creation in Django and paired Edge fixtures; exercise opt-in, opt-out, elapsed or reloaded visits, private/OAuth paths and nonproduction through Web tests. Use a synthetic browser funnel with intercepted third-party transport. Require protected Web and Backend CI plus independent review before release; never generate fake production signups or include production user data in evidence.
