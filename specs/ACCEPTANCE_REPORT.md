# ReaderPod Local End-to-End Acceptance Report (Specs 001–007)

**Date**: 2026-12-07  
**Branch**: `001-article-import-and-library`  
**Platform Targets**: Native iOS 27.0 (`ReaderPod iPhone`) & iPadOS 27.0 (`ReaderPod iPad`), Python 3.12 / Django 5.x + Django Ninja, Cloudflare Workers/Queues/Workflows/R2, Vercel `emulate@0.15.0` (Clerk, Google, Apple, AI)

---

## 1. Automated Verification Summary

| Layer | Suite / Command | Result | Duration |
| :--- | :--- | :--- | :--- |
| **Backend Unit & Contract** | `cd backend && uv run pytest -v` | **75 / 75 PASSED** | `2.6s` |
| **Live Backend + Vercel `emulate` HTTP E2E** | Live Django `runserver` + `emulate` Clerk RS256 JWKS + real internet fetch (`paulgraham.com/read.html`) | **24 / 24 PASSED** | `4.5s` |
| **iOS Core & GRDB.swift (WAL + FTS5)** | `cd ios/Packages/ReaderPodCore && swift test` | **17 / 17 PASSED** | `0.097s` |
| **iOS / iPadOS App + ShareExtension + UITests** | `cd ios && xcodegen generate && xcodebuild build` | **BUILD SUCCEEDED** (0 errors, 0 warnings) | `~8s` |
| **Cloudflare Workers & Workflows** | `cd infra && tsc --noEmit -p tsconfig.json` | **0 errors** | `~2s` |
| **Vercel `emulate` Smoke** | `bash tools/emulate/emulate.sh smoke` | **PASS** (Clerk, Google, Apple, AI) | `~4s` |
| **Repository Hygiene** | Zero AWS services, zero cross-platform UI frameworks, zero secrets, zero hardcoded local paths | **PASS** | `<1s` |

---

## 2. Live HTTP E2E Acceptance Matrix (Specs 001–007)

Executed against a fresh migrated SQLite database, live Django `runserver` (`127.0.0.1:8123`), and live Vercel `emulate` (`127.0.0.1:4000` Clerk JWKS + `127.0.0.1:4003` AI):

| Spec | Scenario | Result | Measured Latency | Observed Evidence |
| :--- | :--- | :--- | :--- | :--- |
| **Infra** | `GET /v1/health` | **PASS** | `4.1 ms` | `200 {"status": "ok", "version": "0.7.0"}` |
| **Infra** | `GET /v1/openapi.json` | **PASS** | `65.3 ms` | `200`, **63 live OpenAPI 3.1 endpoints** |
| **Auth** | Unauthenticated `GET /v1/library/items` | **PASS** | `1.9 ms` | `401 Unauthorized` |
| **Auth** | Real RS256 Clerk JWT minted via `emulate` | **PASS** | — | Verified against live `http://127.0.0.1:4000/v1/jwks` |
| **001** | SSRF private IP block (`http://127.0.0.1:8123/v1/health`) | **PASS** | `33.7 ms` | `400 {"code": "invalid_url", "message": "Blocked non-public IP address: 127.0.0.1"}` |
| **001** | Enqueue real English long-form article (`https://paulgraham.com/read.html`) | **PASS** | `7.7 ms` | `201`, `deduplicated: false`, `import_job_id` issued |
| **001** | Canonical URL dedup with `utm_source` & `utm_medium` (distinct `Idempotency-Key`) | **PASS** | `4.0 ms` | `200`, `deduplicated: true`, identical `library_item.id` |
| **001** | Real live internet fetch & extraction (`ContentExtractionService`) | **PASS** | `713.0 ms` | `"The Need to Read"`, **1,876 words**, **22 blocks**, `first=blk_v1_0000_58942969` |
| **001** | `GET /v1/library/items/{id}/content` | **PASS** | `6.0 ms` | `200`, **22 canonical blocks** with deterministic `locator_id` |
| **001** | `PATCH /v1/library/items/{id}` (pin + archive + restore) | **PASS** | `5.6 ms` | `200`, `state: "archive"`, `is_pinned: true` |
| **002** | `GET /v1/discover/feed` & `GET /v1/discover/preferences` | **PASS** | `8.8 ms` | `200`, `personalization_state: "cold_start_new_user"` |
| **003** | `GET /v1/users/me/language-preferences` & `POST /v1/translations/articles/{id}` (`en -> zh-Hans`) | **PASS** | `103.6 ms` | `202` translation job aligned to `blk_v1_0000_58942969` |
| **004** | Highlight annotation anchored to `locator_id`, TTS voices (5), AI TTS track synthesis | **PASS** | `19.2 ms` | `201` annotation + `200` voices + `202` TTS track |
| **005** | Co-Reader thread create + grounded Q&A (`action_kind: "qa"`) | **PASS** | `11.3 ms` | `201` thread + `200` grounded response |
| **006** | Delta Sync pull, RevenueCat entitlements, Personal Data Export (`Idempotency-Key`) | **PASS** | `7.3 ms` | `200` delta sync + `200` tier + `202` export ready |
| **007** | Newsletter alias provision + Export integrations list | **PASS** | `3.8 ms` | `201` `rp-*@mail.readerpod.example` + `200` integrations |

---

## 3. Real iPhone & iPad Visual Acceptance Walkthrough

Every primary screen was launched on real iOS 27.0 / iPadOS 27.0 simulators, captured via `xcrun simctl io ... screenshot`, and visually inspected:

| Screen | Device | Status | Verified Visual & Functional Criteria |
| :--- | :--- | :--- | :--- |
| **Onboarding** | iPhone | **PASS** | Procedural Metal Bayer 4x4 dithering shader (`Dithering.metal`), Clerk Apple/Google/Email actions, Reduce Motion safe |
| **Queue (Light & Dark)** | iPhone | **PASS** | 48px publication monograms (`PG`, YouTube play, `A`), Liquid Glass `•••` / `👤` header pill, clean 2-line rows, paywall lock indicator, native standalone `Search` tab |
| **Discover** | iPhone | **PASS** | Section-based Editorial Layout (`Top Picks`, `For You` + `See All`), horizontal peek carousels, `EN` badge, truthful reason labels, MT disclosure (`Translated from EN · Show Original`), `+ Save` pill |
| **Inbox** | iPhone | **PASS** | Distraction-free vertical triage list with publication monogram and Liquid Glass chrome |
| **Search** | iPhone | **PASS** | Native standalone `Search` tab (`Tab(role: .search)`) with GRDB FTS5 search field and empty state |
| **Reader (Original & Bilingual)** | iPhone | **PASS** | Top-right Liquid Glass pill (`▶ \| 🌐 \| ↑ \| •••`), locator-aligned paragraph bilingual mode, MT disclosure banner, highlighted passage + note card |
| **Reader + Audio Mini Player** | iPhone | **PASS** | Synchronized blue active-reading paragraph highlight + floating Liquid Glass Audio Mini Player (`Original TTS · 1x`, pause, +15s, dismiss) |
| **Appearance Sheet** | iPhone | **PASS** | 4 themes (`Light`, `Dark`, `Sepia`, `Pure Black`), 4 font families (`New York`, `SF Pro`, `PingFang`, `SF Mono`), live font size & line spacing controls |
| **AI Co-Reader Sheet** | iPhone | **PASS** | Canonical locator grounding card, `Allow External Context` toggle, quick prompt chips (`Explain Key Term`, `Core Argument`, `Background Context`), composer |
| **Profile & Settings** | iPhone | **PASS** | RevenueCat Free/Pro card with Zero Data Loss Guarantee, Notebook, Subscriptions (feed warning badge), Archive |
| **Notebook** | iPhone | **PASS** | Color filter pills (`All`, `Yellow`, `Blue`, `Green`, `Pink`), highlighted quote + note card, human-readable passage label (`Paragraph 3`), `Jump to Passage`, search bar |
| **iPad Split View** | iPad Pro 13" | **PASS** | Multi-column `NavigationSplitView` sidebar toggle + Queue pane (`PG`, YouTube, `A` monograms) + live `ArticleReaderView` detail pane with Liquid Glass pill |

---

## 4. Real Defects Caught & Fixed During Acceptance

1. **Backend SQLite `sslmode` crash (`backend/readerpod/settings.py`)**: `dj_database_url.parse(..., ssl_require=True)` crashed `manage.py migrate` whenever `DATABASE_URL=sqlite://...` was used. Fixed to disable `ssl_require` for SQLite URLs.
2. **Local multi-process R2 content sharing (`backend/apps/library/storage.py`)**: Added optional `LOCAL_R2_DIR` filesystem backing so local Django `runserver` and extraction workers share R2 JSON blobs without requiring live Cloudflare R2 credentials.
3. **ShareExtension version mismatch warning (`ios/project.yml`)**: Set explicit `CURRENT_PROJECT_VERSION: "1"` and `MARKETING_VERSION: "1.0.0"` on both `ReaderPodApp` and `ShareExtension`, plus ad-hoc Simulator signing (`CODE_SIGN_IDENTITY: "-"`).
4. **Raw `blk_v1_*` locator hashes & duplicated H1 in Reader / Notebook / Audio UI**:
   - Removed raw `blk_v1_*` hash from `ArticleReaderView` header and `AudioMiniPlayerView` (fixing 2-line text wrapping of `Original TTS`).
   - Replaced raw `blk_v1_*` hash with human-readable `"Paragraph N"` in `NotebookView` and `AudioFullPlayerSheetView`.
   - Deduplicated leading `heading` block in `ArticleReaderView` when it matches `item.title`, and fixed doubled `AA Aa · Light` pill label to `AA Light`.

---

## 5. Remaining Staging Cloud Gate (Requires Provisioned Cloud Credentials)

- Live Cloudflare Containers cold-start/p95 benchmark & PlanetScale Postgres round-trip measurement (`docs/adr/0002` & `0004`).
- Production Clerk / PostHog / RevenueCat API key wiring for TestFlight / App Store builds.
