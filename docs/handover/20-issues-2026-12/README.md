# ReaderPod 20-Issue Backend Handover & Read-Only Ops Verification (`2026-12-17`)

> **Handover Only — Do Not Merge into `main` or Apply `.patch` to `ios/`**
>
> All 20 backend issues across Batch 1 and Batch 2 are merged to `main` (HEAD `ccfd58a`), auto-published to Cloudflare production (`readerpod-edge-gateway` deployment `af1c15ca-fc5e-48c6-8f69-fdc960d05e30`, version `c7bd4fa9-00fa-4ef8-a3bc-24a9abbc76cf`, `2026-12-17T01:10:40Z`), and **CLOSED**. This branch preserves the full audit/delivery ledgers, the optional `#7` Swift UI patch for Dot's iOS track, and the read-only production ops verification for `#421` and `#336`.

## Ownership Boundary (Confirmed with Alex)

- **Backend Handover & Read-Only Ops (this branch)**:
  - Delivery ledgers ([`20_issues_delivery_report.md`](./20_issues_delivery_report.md), [`10_issues_audit_and_delivery.md`](./10_issues_audit_and_delivery.md))
  - Optional `#7` 3-file Swift patch preserved unapplied for handover ([`issue7_ios_optional.patch`](./issue7_ios_optional.patch))
  - `#421` read-only production secret-binding & Email Routing verification (zero secret values read/displayed/transmitted/modified/rotated; zero real emails sent or read)
  - `#336` separation of verified first-party / read-only gateway evidence vs. still-unverified external retention unknowns (zero vendor contact, zero retention config edits, zero data deletion)
- **Dot's Track (untouched here)**:
  - Official sign-in & signed TestFlight (including Apple TN3194 / Clerk deletion end-to-end)
  - iOS client acceptance (including whether/when to apply [`issue7_ios_optional.patch`](./issue7_ios_optional.patch))
  - `#399` paywall unification (`discover_owner_paywall.json` & approval workflow untouched)
- **Production Guardrails Honored**: Zero changes to `main`, zero changes to paywall list, zero changes to production Cloudflare/PlanetScale configuration, zero changes to deployment protection or `.github/workflows/`.

---

## Files in This Handover Directory

| File | Purpose |
| --- | --- |
| [`README.md`](./README.md) | This handover index + read-only `#421` and `#336` ops verification |
| [`20_issues_delivery_report.md`](./20_issues_delivery_report.md) | Full 20-issue delivery ledger (Batch 1 + Batch 2 PRs, merge commits, `Backend CI` publish runs, live readbacks) |
| [`10_issues_audit_and_delivery.md`](./10_issues_audit_and_delivery.md) | Batch 1 deep architectural audit, 6 Codex over-defense anti-patterns removed, per-issue breakdown |
| [`issue7_ios_optional.patch`](./issue7_ios_optional.patch) | Optional 3-file Swift UI guard diff from `#7` (handover only — NOT applied to `ios/`, NOT merged) |

---

## 1. `#421` Email Forwarding End-to-End Read-Only Ops Verification

**Overall Result**: **BLOCKED on 4 missing production ops bindings/routes** (no authorized isolated production test address exists; **zero real emails sent**, **zero secret values read/modified/rotated**, **zero real accounts/emails touched**). Code-level fail-closed security is **verified & live**.

### 1.1 Architecture & Production Secret Binding Status (Read-Only Metadata Only)

Inspected via read-only Cloudflare API (`GET /accounts/{account_id}/workers/scripts`, `GET .../secrets`, `GET .../settings`, `GET .../deployments`) on `2026-12-17T01:25Z` against account `d8f6630c7869111a5139bc5ed4d24ace` (binding **names and types only** — Cloudflare API never exposes secret values, and zero secret values were read, displayed, or modified):

- **Single Production Worker Hosting Both Sides**:
  - Deployed `readerpod-*` Workers in account: `readerpod-edge-gateway` (`handlers: ["fetch", "handleFetch", "scheduled", "queue", "email"]`, deployed `2026-12-17T01:10:40Z`, deployment `af1c15ca-fc5e-48c6-8f69-fdc960d05e30`, custom domains `getreaderpod.app` and `api.getreaderpod.app`) and `readerpod-synthetic-linux` (isolated QA). There is **no separate standalone Email Worker**.
  - Inside [`infra/workers/index.ts`](../../../infra/workers/index.ts), `readerpod-edge-gateway` runs both the `email()` handler (`handleInboundForwardedEmail`) and constructs `DjangoBackendContainer.envVars`, forwarding `env.EMAIL_WORKER_SECRET` and `env.READERPOD_NEWSLETTER_DOMAIN` directly into the Django container (`lines 4315-4318`).
- **Observed Secret Binding Presence on `readerpod-edge-gateway`**:
  - Bound `secret_text` names (10 total): `CF_AIG_TOKEN`, `CLOUDFLARE_R2_ACCESS_KEY_ID`, `CLOUDFLARE_R2_SECRET_ACCESS_KEY`, `DATABASE_URL`, `DJANGO_SECRET_KEY`, `GMAIL_CLIENT_ID`, `GMAIL_CLIENT_SECRET`, `POSTHOG_HOST`, `POSTHOG_PROJECT_TOKEN`, `WORKER_SHARED_SECRET`.
  - **`EMAIL_WORKER_SECRET`**: **NOT BOUND** (`has_EMAIL_WORKER_SECRET_binding: false`). Because `DjangoBackendContainer` inherits `EMAIL_WORKER_SECRET` from Worker `env`, **neither the Edge Worker side nor the Django container side currently has `EMAIL_WORKER_SECRET` bound in production**.
  - **`READERPOD_NEWSLETTER_DOMAIN`**: **NOT BOUND** (`has_READERPOD_NEWSLETTER_DOMAIN_binding: false`, also absent from [`infra/wrangler.jsonc`](../../../infra/wrangler.jsonc)). Django therefore falls back to the non-routable placeholder `mail.readerpod.example` ([`backend/apps/extended/service.py`](../../../backend/apps/extended/service.py)).

### 1.2 Cloudflare Email Routing & DNS Status on `getreaderpod.app` (Read-Only, Destinations Redacted)

Inspected via read-only `GET /zones/9622eee1863b102d47b50b913fad865b/email/routing`, `/rules`, `/rules/catch_all`, and `/dns_records` (non-worker forwarding destinations redacted before output):

- **Zone Email Routing Status**: `enabled: true`, `status: "ready"` on apex `getreaderpod.app` (`MX` -> `route1/2/3.mx.cloudflare.net`, `SPF` + `DKIM` + `_dmarc` `p=reject` present).
- **Routing Rules**:
  - 5 enabled literal `forward` rules exist (`hello@`, `privacy@`, `support@`, `legal@`, `founder@getreaderpod.app` -> `[REDACTED_NON_WORKER_DESTINATION]`).
  - `catch_all` rule (`cb5bbe3a378746d4accb37ab09b9a512`): `enabled: false`, `action: drop`.
  - **Worker routing rules (`action.type === "worker"`)**: **`0`** — no rule routes any inbound address or subdomain to `readerpod-edge-gateway`.
- **Subdomain DNS**: Zero `MX` records exist for `mail.getreaderpod.app` (existing mail DNS records are apex `getreaderpod.app` MX/SPF/DMARC, `cf-bounce.getreaderpod.app` MX/SPF/DKIM, and `clkmail.getreaderpod.app` CNAME for Clerk).

### 1.3 Exact Production Blockers Preventing Live Synthetic E2E Delivery

1. **Unbound `EMAIL_WORKER_SECRET` on `readerpod-edge-gateway` (affects both Worker and Django Container)**: `handleInboundForwardedEmail` fails closed (`BACKEND_UNCONFIGURED`), and Django `_verify_email_worker_auth` fails closed (`401`).
2. **Unbound `READERPOD_NEWSLETTER_DOMAIN`**: Newly provisioned aliases default to non-routable `mail.readerpod.example`.
3. **No Email Routing Worker Rule / No Subdomain MX**: Inbound mail to `rp-*@...` cannot invoke `readerpod-edge-gateway`'s `email()` handler.
4. **No Authorized Isolated Production Test Address or Synthetic Clerk Account Session**: Per policy, no real email was sent and no real user alias/inbox was touched.

### 1.4 Existing Verified Evidence & Confirmed Hardening Note (Recorded on Issue `#421`)

- **Automated Isolated Two-Account Evidence (CI Passed & Deployed via [PR #450](https://github.com/alexj11324/readerPod/pull/450), Run `49940300611`)**:
  - [`backend/apps/extended/tests/test_forwarded_newsletter_ownership.py`](../../../backend/apps/extended/tests/test_forwarded_newsletter_ownership.py): Two synthetic owners (Alice/Bob), cross-owner isolation, fail-closed unset secret, rotation/disable, zero legacy R2 reads.
  - [`infra/workers/__tests__/integrations-emulate.test.mjs`](../../../infra/workers/__tests__/integrations-emulate.test.mjs) & [`infra/workers/__tests__/django-container-env.test.mjs`](../../../infra/workers/__tests__/django-container-env.test.mjs): Full `email()` -> Django `POST /v1/extended/internal/newsletters/inbound` -> `GET /v1/integrations/forwarding/inbox` owner-scoped lifecycle and `DjangoBackendContainer.envVars` forwarding.
- **Live Production Unauthenticated Readbacks (`2026-12-17T01:26Z`)**:
  - `GET https://api.getreaderpod.app/v1/integrations/forwarding/inbox` (no auth) -> **`401`** (fail-closed)
  - `GET https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1/extended/newsletters/alias` (no auth) -> **`401`** (fail-closed)
- **Confirmed Minor Hardening Finding (recorded on `#421`, not pushed to `main`)**:
  - `POST https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1/extended/internal/newsletters/inbound` with `{}` and no auth header returns **`422`** (Django Ninja schema validation runs before in-handler `_verify_email_worker_auth` because the decorator sets `auth=None` in [`backend/apps/extended/api.py`](../../../backend/apps/extended/api.py) and Edge forwards `/v1/extended/internal/*`). Valid payloads still fail closed with `401 invalid_worker_secret` before ingestion, so no unauthorized ingestion is possible; blocking `/v1/extended/internal/*` at Edge `fetch()` (or using a Ninja `auth=` guard) is recommended as a follow-up hardening PR.

---

## 2. `#336` External Retention Unknowns: Verified Evidence vs. Still Unverified

Per handover scope: **zero vendor contact, zero retention config changes, zero data deletion, zero real logs inspected**. Authoritative spec matrix lives in [`specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md`](../../../specs/006-ios-ipados-sync-and-data-portability/account-erasure-verification.md).

### 2.1 Verified / Existing Evidence

1. **First-Party Isolated Storage & Database Erasure (CI Passed & Deployed via [PR #377](https://github.com/alexj11324/readerPod/pull/377) / `4175ecc`, Run `49946448121`)**:
   - Synthetic Alice / Bob / Zone A tests verify `_purge_owner_application_storage(user=alice)` deletes 100% of Alice's PostgreSQL translation/library/sync rows and `private/<alice_id>/` + `exports/<alice_id>/` storage objects, rolls back atomically inside `transaction.atomic()` if any target object remains, and leaves Bob and Zone A public translations untouched.
2. **Zone B/C Private Cache Isolation vs. Zone A Cache Preservation**:
   - Private/non-public translation requests bypass shared R2 caches and single-flight coalescing (`X-ReaderPod-Cache: BYPASS`, `Cache-Control: private, no-store`, `Vary: Authorization`), while Zone A public caching from `#8` remains intact.
3. **Prospective Cloudflare AI Gateway Request Headers Deployed**:
   - Both Edge Worker ([`infra/workers/ai/translation.ts`](../../../infra/workers/ai/translation.ts)) and Django (`OpenAIGatewayTranslationClient.translate_blocks`) send `cf-aig-collect-log-payload: false` and `cf-aig-skip-cache: true` on full-text translation calls.
4. **Live Production Public Endpoints Readback (`2026-12-17T01:26Z`)**:
   - `GET https://getreaderpod.app/privacy` -> **`200`** (`3885` bytes, `text/html; charset=utf-8`, served directly from [`infra/workers/legal-pages.ts`](../../../infra/workers/legal-pages.ts)).
   - `GET https://api.getreaderpod.app/privacy` -> **`200`** (`3885` bytes).
   - `POST https://api.getreaderpod.app/v1/sync/account/erasure-requests` (no auth) -> **`401`** (fail-closed without auto-provisioning).
5. **Read-Only Production Cloudflare AI Gateway Config Snapshot (`GET /accounts/{account_id}/ai-gateway/gateways/readerpod-ai-gateway`, `2026-12-17T01:25Z`, UNMODIFIED, ZERO LOGS READ)**:
   - `id`: `"readerpod-ai-gateway"`
   - `collect_logs`: **`true`** (gateway-wide logging is currently enabled)
   - `zdr`: **`false`** (gateway-level Zero Data Retention toggle is currently off)
   - `cache_ttl`: `3600` (`cache_invalidate_on_update: true`)
   - `log_management`: `10000000`, `log_management_strategy`: `"DELETE_OLDEST"`
   - `authentication`: `true`
   - `modified_at`: `"2026-12-09 07:05:40"`
   - *Interpretation*: This read-only snapshot confirms that gateway-level `collect_logs` is `true` and `zdr` is `false` (unchanged since Dec 9). Therefore, full-text translation payload suppression currently relies solely on the newly deployed per-request `cf-aig-collect-log-payload: false` and `cf-aig-skip-cache: true` headers rather than a gateway-wide ZDR/no-log policy.

### 2.2 Still Unverified / External Retention Unknowns (Open — Not Claimed Verified)

1. **Google Vertex AI / Gemini Downstream Prompt & Abuse-Monitoring Retention (`google-vertex-ai/google/gemini-3.8-flash`)**:
   - Cloudflare AI Gateway headers do **not** control or prove Google Cloud / Vertex AI ZDR or exemption from Google abuse-monitoring logs. Requires direct verification against the production GCP project and contractual ZDR status (no vendor contacted here).
2. **Cloudflare AI Gateway Per-Request Header Enforcement & Historical Logs**:
   - Because gateway-level `collect_logs` is `true` and `zdr` is `false`, per-request `cf-aig-collect-log-payload: false` has **not** yet been verified by issuing an approved synthetic full-text translation call and reading back that exact synthetic correlation ID's gateway log metadata (`collect_log_payload: false`).
   - Pre-`4175ecc` historical AI Gateway logs (under `log_management: 10000000 / DELETE_OLDEST`) and non-payload metadata/counters remain unpurged and uninspected (zero logs read, zero retention config edited, zero data deleted).
3. **Clerk Production Account Deletion & Anti-Resurrection Fencing** *(Dot / official sign-in & future PlanetScale Change Gate track)*:
   - First-party storage purge does not invoke Clerk Backend API (`DELETE /v1/users/{id}`) or handle signed `user.deleted` webhooks yet; public erasure endpoint remains intentionally non-destructive `503` for authenticated existing owners until end-to-end Clerk deletion + fencing (and any schema migration via PlanetScale Change Gate) are approved.
4. **Sign in with Apple Token Revocation (Apple TN3194) & Signed iOS App Store Guideline 5.1.1(v) Flow** *(Dot's signed TestFlight & iOS track)*:
   - Requires signed iOS release build verification for in-app initiation, Clerk deletion confirmation, Apple token revocation / manual fallback instructions, local iOS (`GRDB.swift` / `CoreSpotlight` / PDF-EPUB) cleanup, `PrivacyInfo.xcprivacy`, and App Store Connect App Privacy Details.
5. **Unattributed Historical Shared R2 Cache Entries**:
   - Historical shared R2 keys created before strict zone separation (`cache/translations/v1/*`, `v2/*`, global TTS/summary caches) have no per-owner attribution and are not attributed or bulk-deleted during per-owner erasure.

---

## 3. `#7` Optional Swift Patch Handover Notes (For Dot — Do Not Merge Here)

- File: [`issue7_ios_optional.patch`](./issue7_ios_optional.patch) (164 lines, untouched unified `git diff` against `ios/`).
- Touches 3 Swift files (unapplied in this repo):
  1. `ios/Apps/ReaderPodApp/Features/Audio/AudioPlayerController.swift`: guard `targetItem.transcriptSegments.isEmpty` / `item.transcriptSegments.isEmpty` so completed transcripts are never re-transcribed.
  2. `ios/Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift`: prevent origin refetch (`!hasCompletedTranscript`) and prevent `applyExtractedWebArticle` from overwriting non-empty `transcriptSegments`.
  3. `ios/Apps/ReaderPodApp/SharedUI/TranscriptReaderView.swift`: remove the "Transcribe Again" button & replacement confirmation dialog on completed transcripts, and guard `displayedSegments.isEmpty`.
- **Action for Dot**: Inspect and, if desired on the iOS track, apply via `git apply docs/handover/20-issues-2026-12/issue7_ios_optional.patch` on a dedicated iOS branch with macOS Xcode & simulator verification.
