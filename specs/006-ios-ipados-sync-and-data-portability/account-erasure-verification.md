# Private Translation Retention & Account Erasure Verification (#336)

This document separates **verified first-party application behavior** (proven exclusively on isolated synthetic fixtures with zero real user data or live provider calls) from **third-party processor retention unknowns** and **signed iOS App Store Guideline 5.1.1(v) release prerequisites**.

---

## 1. Verified First-Party Behavior (Isolated Synthetic Fixtures Only)

- **Owner-scoped deletion removes ONLY the target account's private translations and files**:
  - Verified with two synthetic owners (**Alice** & **Bob**) plus **Zone A public catalog & public translations** on isolated database + disk-backed local R2 (`LOCAL_R2_DIR`) and local binary stores.
  - Purging Alice via `_purge_owner_application_storage(user=alice)` deletes 100% of Alice's:
    - PostgreSQL `TranslationArtifact` (including private translations on both Zone C private articles and Zone A public articles), `TranslationSegment`, `TranslationJob`, `TranslationQuotaLedger`, `UserLanguagePreference`, `LibraryItem`, `Highlight`, `Note`, `ListeningProgress`, `ReadingHistoryEvent`, `SyncChangeLog`, `SyncCursor`, `ExportJob`, `FeedSubscription`, `ImportJob`, `TranscriptDocument` (private), `CanonicalArticle` (private), `ContentMigrationLedger`, extended app rows, and `UserProfile`.
    - Owner-scoped R2 / local binary prefixes `private/<alice_id>/` (translation `.json`, `.md`, `.sidecar.json`; article `.json`, `.md`, `.sidecar.json`; transcripts; PDF/EPUB originals; private audio) and `exports/<alice_id>/`.
  - **Fail-closed storage verification**: If any key under `private/<alice_id>/` or `exports/<alice_id>/` remains after sweep, `_purge_owner_application_storage` raises inside `transaction.atomic()`, rolling back all PostgreSQL deletions rather than committing partial deletion or claiming completion.
  - **Peer & Zone A preservation**: Bob's profile, private articles, private translations (`.json`, `.md`, `.sidecar.json`), segments, PDF/EPUB originals, audio, and export ZIPs remain **100% untouched**. Zone A public articles, public translations (`public-translations/...`), and unattributable historical shared cache entries remain **100% untouched**.
- **Public Zone A caching preserved; Private Zone B/C bypass isolated**:
  - Edge Worker `/v1/translations/blocks` and `/v1/translations/blocks/stream` preserve shared Zone A R2 v2 caching and isolate-level single-flight deduplication (`#8`, 0 duplicate LLM calls on public cache hits).
  - Requests marked `visibility_zone: "private"` (or any non-`"public"` zone), `cache_bypass: true`, or `X-ReaderPod-Visibility-Zone: private` bypass shared R2 reads/writes and cross-request single-flight coalescing (`X-ReaderPod-Cache: BYPASS`, `Cache-Control: private, no-store`, `Vary: Authorization`).
- **Prospective Cloudflare AI Gateway privacy headers on full-text translation**:
  - Both Edge Worker (`infra/workers/ai/translation.ts`) and Django (`OpenAIGatewayTranslationClient.translate_blocks`) send `cf-aig-collect-log-payload: false` and `cf-aig-skip-cache: true` on full-text translation calls without changing public Discover card metadata policy.
- **Honest non-destructive API hold (zero false receipts, zero schema migrations)**:
  - `POST /v1/sync/account/erasure-requests` and `GET /v1/sync/account/erasure-requests/{job_id}` use `ExistingClerkBearerAuth`: unauthenticated callers and unprovisioned Clerk subjects receive `401` without auto-provisioning a `UserProfile`; authenticated existing accounts receive non-cacheable `503` (`error_code: account_erasure_unavailable`, `Cache-Control: private, no-store`, `Vary: Authorization`).
  - No deletion runs on public endpoints, and no fabricated `ErasureAuditReceipt` (`clerk_deleted=true`) is created or reissued from legacy `?receipt_token=` queries.
- **Consistent versioned privacy disclosure**:
  - `GET` and `HEAD` `/privacy` (and `/privacy/`) serve the checked-in disclosure directly from `infra/workers/legal-pages.ts` without proxying to the marketing site origin, distinguishing temporary translation permission from downstream provider zero retention and noting saved private translation persistence.

---

## 2. Third-Party Processor & External Retention Unknowns (Unverified — Listed Separately)

First-party storage tests and AI Gateway request headers do **NOT** prove zero retention or deletion at external processors. Each item below remains explicitly open and requires separate account/vendor verification before claiming end-to-end zero retention or completed erasure:

1. **Google Gemini / Vertex AI downstream prompt & abuse-monitoring retention**:
   - Sending `cf-aig-collect-log-payload: false` and `cf-aig-skip-cache: true` configures Cloudflare AI Gateway only; it does **not** certify Google Cloud / Vertex AI Zero Data Retention (ZDR) or exemption from Google's abuse-monitoring/safety logging (see [Google Vertex AI Zero Data Retention documentation](https://docs.cloud.google.com/gemini/platform/resources/zero-data-retention)).
   - Effective downstream retention must be verified directly against the approved production GCP project, model endpoint, and Google Cloud ZDR / contractual terms.
2. **Cloudflare AI Gateway historical log retention & metadata/billing logs**:
   - `cf-aig-collect-log-payload: false` applies prospectively to new full-text translation calls only; it does **not** retroactively purge historical AI Gateway payload logs, nor does it eliminate non-payload gateway metadata, request counters, or billing/observability records.
   - Verification on a future approved synthetic request requires reading back `collect_log_payload: false` for that exact synthetic correlation ID (never inspecting real user payloads).
3. **Clerk account deletion acknowledgement (and future anti-resurrection fencing)**:
   - `_purge_owner_application_storage` purges first-party PostgreSQL and R2 storage only; it does **not** call Clerk Backend API (`DELETE /v1/users/{id}`) or verify a signed Clerk `user.deleted` webhook.
   - Before activating real end-to-end erasure, wire authorized Clerk deletion acknowledgement and an owner-subject freeze/drain step (if a dedicated schema column is added for durable subject fencing, ship it as an explicit PlanetScale Change Gate schema release so ordinary code deploys remain unblocked).
4. **Sign in with Apple token revocation (Apple TN3194)**:
   - Clerk's native iOS Sign in with Apple ID-token sign-in flow does not expose a revocable Apple refresh/access token to the backend (`Clerk.shared.auth` consumes an ID token, not an Apple OAuth authorization code).
   - Per [Apple Technical Note TN3194](https://developer.apple.com/documentation/technotes/tn3194-handling-account-deletions-and-revoking-tokens-for-sign-in-with-apple), when revocable Apple credentials are unavailable, the service must still perform actual ReaderPod + Clerk account/data deletion and present clear manual Apple-ID revocation instructions (or capture an Apple authorization code for server-side `/auth/revoke` in the signed iOS release).
5. **Unattributed historical shared cache entries**:
   - Historical shared R2 objects created prior to strict zone separation (e.g., `cache/translations/v1/*`, `cache/translations/v2/*`, global TTS synthesis cache, or shared summary cache entries) carry no per-owner attribution.
   - Per-owner account erasure does **not** attribute, enumerate, or bulk-delete shared historical cache entries; any historical cache expiration or lifecycle policy must be handled separately without misrepresenting it as per-account erasure.

---

## 3. Remaining Signed iOS App Store Guideline 5.1.1(v) Prerequisites (Out of Scope of Backend/Worker PR)

- End-to-end in-app account deletion initiation, confirmation, real Clerk deletion acknowledgement, Apple TN3194 revocation (or post-deletion manual instruction flow), and verified owner-only local iOS cleanup (`GRDB.swift`, `CoreSpotlight`, owner-scoped PDF/EPUB files) on a **signed** iOS release build (support email is not a substitute; see [App Review Guideline 5.1.1(v)](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion)).
- Alignment of in-app translation permission wording (distinguishing temporary translation permission from saved translation persistence), `PrivacyInfo.xcprivacy`, and App Store Connect [App Privacy Details](https://developer.apple.com/app-store/app-privacy-details/) on the final signed candidate.
