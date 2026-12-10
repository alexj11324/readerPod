# ADR-0051: Core Spotlight Local Article Indexing, Privacy Boundaries & System Dictionary Verification

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#51` (linked with `#28`, `#30`, `#31`, `#47`, Spec `006`)
- **Supersedes**: None (new opt-in local system search capability complementing existing GRDB/SQLite FTS5 in-app search)

## Context

ReaderPod's iOS/iPadOS client already provides fast, offline-first in-app full-text search backed by **GRDB/SQLite FTS5** (`local_search_fts` in `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/ReaderPodDatabase.swift`) and native SwiftUI `.searchable(...)` (`ios/Apps/ReaderPodApp/SharedUI/LibrarySearchView.swift`). Spec `006` (`specs/006-ios-ipados-sync-and-data-portability/spec.md` §FR-004, §FR-008, §SC-006) plans iOS/iPadOS system Spotlight search and verifiable erasure, while Issue `#51` specifies strict privacy, revocation, performance (`#30`), and non-goal boundaries.

Audit of `origin/main` (`51f6bcf`) confirmed:
1. **In-app FTS5 search is live and MUST remain primary**: `ReaderPodDatabase.searchOffline(query:state:)` queries `local_search_fts` (`title`, `authorsText`, `tagsText`, `note`, `cachedContentText`) synchronously and offline. Core Spotlight MUST NOT replace FTS5 or be treated as a synchronous database.
2. **Zero Core Spotlight implementation exists today**: No `CoreSpotlight` / `CSSearchableIndex` / `NSUserActivity` continuation (`CSSearchableItemActionType`) exists in `ios/`.
3. **Existing URL scheme supports direct deep-link extension**: `ios/project.yml` and `Info.plist` already declare `CFBundleURLSchemes: [app.readerpod.ios, readerpod]`, and `ReaderPodApp.swift` routes `readerpod://oauth/...` and `readerpod://save?...` via `.onOpenURL`. Extending routing cleanly with `readerpod://article/<id>` + native `.onContinueUserActivity(CSSearchableItemActionType)` requires zero App Intents or Shortcuts.
4. **Existing selection menu preserves native Apple Look Up**: `TextKit2ParagraphView.swift` (and Task 4 / ADR-0047's `TextKit2SelectionMenuBuilder`) filters only `.standardEdit` from `suggestedActions`, preserving Apple's `.lookup` (`UIReferenceLibraryViewController`) without building a custom dictionary service.

## Native First / OSS Second Evaluation (Issue `#31`)

Per ReaderPod's **Native First / OSS Second** governance gate (Issue `#31`, deployment target iOS `18.0`, Swift `6.0` strict concurrency):

| Capability | Apple Native SDK API Evaluated | Decision | Rationale |
| :--- | :--- | :--- | :--- |
| **System-wide local article search** | `CoreSpotlight` (`CSSearchableIndex.default()`, `CSSearchableItem`, `CSSearchableItemAttributeSet(contentType:)`) | **Adopt (Opt-In)** | Built into iOS/iPadOS 18+, zero third-party dependencies, encrypted on-device under iOS Data Protection, bounded batch async writes, instant domain/item/full deletion APIs. |
| **Spotlight result opening** | Native `NSUserActivity` (`CSSearchableItemActionType` / `CSSearchableItemActivityIdentifier`) + SwiftUI `.onContinueUserActivity` + existing `readerpod://article/<id>` URL router | **Adopt** | Zero App Intents / Shortcuts overhead; reuses existing SwiftUI article navigation (`store.selectedArticleID`) after account authorization verification. |
| **In-app library search** | Existing `GRDB.swift` SQLite WAL + `FTS5` (`local_search_fts`) + SwiftUI `.searchable` | **Retain unchanged** | Synchronous, deterministic, offline-first full-text search across articles, transcripts, tags, and notes. Spotlight is an optional OS-level discovery index, NEVER a database. |
| **In-reader dictionary lookup** | Apple native `UITextView` selection `.lookup` (`UIMenu.Identifier.lookup`) + `UIReferenceLibraryViewController` | **Retain & verify** | Native system dictionaries (English, CJK, bilingual, offline downloadable assets) with zero custom dictionary service or third-party licensing cost. |
| **Siri / App Intents / Shortcuts** | `AppIntents` / `AppShortcutsProvider` / `NSUserActivity.isEligibleForPrediction` | **Explicitly Excluded** | Prohibited by Issue `#51` & `#28` scope boundary. |

## Decisions

### 1. Privacy Boundaries, Opt-In Defaults & Three-Zone Isolation (Zone A / B / C)

1. **Fail-Closed Opt-In Defaults**:
   - `SpotlightPrivacySettings.isSpotlightIndexingEnabled` defaults to **`false`**. ReaderPod indexes **zero** items in Core Spotlight until the user explicitly opts in via Settings.
   - `SpotlightPrivacySettings.includePrivateNewslettersAndDocs` defaults to **`false`** even after Spotlight indexing is enabled.
   - Both settings are stored as tiny scalar `Bool` preferences in `UserDefaults` (strictly `< 64 KB` D3 budget, already covered by `PrivacyInfo.xcprivacy` `NSPrivacyAccessedAPICategoryUserDefaults` reason `CA92.1`).
2. **Strict Three-Zone Data Isolation**:
   - **Zone A (Public Catalog)**: Core Spotlight is strictly **device-local**. Indexed data NEVER writes back to Zone A public discovery, Cloudflare R2 public caches, Edge Workers, or Django/PostgreSQL.
   - **Zone B (User Private Library — Standard Web/Feed/Media Articles)**: Eligible ONLY when `isSpotlightIndexingEnabled == true`, user is authenticated/authorized, `importStatus == .ready`, and `accessState` is `.publicFull` or `.authorizedFull`.
   - **Zone B/C (Private Newsletters & Local Imported Documents)**: Signal-driven classification (zero hardcoded publisher domain lists per `AGENTS.md` D9):
     - **Private Newsletters**: Gmail / forwarded email items (`gmail-*`, `fwd-*`, `readerpod-mail://`, `mail.google.com`, `accounts.google.com`, private newsletter tags).
     - **Private Local Documents**: Local PDF, EPUB, Markdown, HTML, and TXT imports (`readerpod://local-pdf/...`, `readerpod://local/...`, `file://`, `sourceDomain` in `local`/`local-pdf`/`local-file`).
     - Both categories are **excluded by default** and indexed ONLY when `includePrivateNewslettersAndDocs == true`.
     - Even when explicitly opted in, Spotlight receives **only bounded metadata + a maximum 500-character snippet** (`maxSnippetLength = 500`), NEVER full private newsletter or local document bodies!
   - **Hard Exclusions (NEVER Indexed)**:
     - Paywall previews and incomplete/failed items (`accessState` in `.paywallPreview`, `.partialExtraction`, `.fetchFailed`, `.unsupportedFormat`).
     - Unready imports (`importStatus` in `.queued`, `.processing`, `.fallback`, `.failed`).
     - Poisoned Gmail login-wall items (`accounts.google.com` or `"Sign in to continue to Gmail"`).
     - Deleted items, revoked items, items with empty canonical IDs or blank titles.
3. **Zero PII in Spotlight Identifiers**:
   - **Account-Scoped Opaque Domain Identifier**:
     `app.readerpod.spotlight.<sha256_prefix_16("readerpod.spotlight.v1:" + lowercasedAccountID)>`
     computed with `CryptoKit.SHA256`. Raw email addresses and raw Clerk `user_id` values NEVER appear in Spotlight `domainIdentifier` or `uniqueIdentifier`.
   - **Deterministic Item Identifier**:
     `article:<canonical_id>` (rejects empty strings, whitespace, control characters, path traversal `..`, and `/` separators).
   - **Canonical Deep-Link URL**:
     `readerpod://article/<percent-encoded-canonical_id>` matching `ios/project.yml`'s existing `readerpod` URL scheme.

### 2. Revocation, Cleanup & Lifecycle Sync Semantics

Every privacy-sensitive lifecycle event compiles deterministically through `CoreSpotlightIndexingPolicy.plan(for:)` in `ReaderPodCore` and executes immediately (cancelling pending debounced upserts and bumping a monotonic `generation` counter so racing background writes can NEVER re-insert deleted/revoked items):

| Lifecycle Event | Core Spotlight Action | Guarantees |
| :--- | :--- | :--- |
| **Opt-Out Toggle** (`enabled: true → false`) | `deleteAllSearchableItems()` + cancel pending queue | Immediate complete device wipe; zero new writes while disabled. |
| **Private Content Opt-Out** (`includePrivate: true → false`) | `deleteSearchableItems(withIdentifiers: privateIDs)` | Removes all previously indexed private newsletters & local documents immediately. |
| **Sign-Out** | `deleteAllSearchableItems()` + clear persisted domain hash | Prevents any residual entries from leaking to a subsequent account on the same device. |
| **Account Erasure (`401 account_erased` / Delete Account)** | `deleteAllSearchableItems()` + clear persisted domain hash | Fulfills Spec `006` §FR-008 & §SC-006 local wipe alongside GRDB and caches. |
| **Account Switch (`A → B`)** | `deleteAllSearchableItems()` + delete domain `A`; re-index `B` ONLY if opted in & authorized | Strict cross-account isolation; zero cross-account residue. |
| **Single / Bulk Article Delete** | `deleteSearchableItems(withIdentifiers: [article:<id>])` | Immediate targeted purge; cancels any queued upsert for the deleted ID(s). |
| **Cache Clear (`clearLocalCachesAndNotifications`)** | `deleteAllSearchableItems()` | Guarantees cache clear purges Spotlight index cleanly. |
| **Entitlement / Access Revocation** | `deleteSearchableItems(withIdentifiers:)` (or domain delete when account-wide) | Immediately removes items that lost access rights. |
| **Metadata / Access Update** | Re-evaluate policy → debounced upsert if `.eligible`, or **immediate delete** if transitioned to excluded (e.g., `.paywallPreview`, `.fetchFailed`, private opt-out) | Keeps title/authors/tags/snippet fresh and auto-revokes newly restricted items. |

### 3. Deep-Link Routing & Fail-Closed Account Authorization

When iOS delivers a Spotlight selection via SwiftUI `.onContinueUserActivity(CSSearchableItemActionType)` or `.onOpenURL` (`readerpod://article/<id>`):
1. `SpotlightActivityRouter` extracts the canonical `articleID` synchronously (never sending non-`Sendable` `NSUserActivity` across actor boundaries).
2. `CoreSpotlightIndexingPolicy.evaluateOpenRequest(...)` / `canOpenSpotlightItem(identifier:currentAccountID:isAuthorized:indexedDomainIdentifier:authorizedArticleIDs:)` enforces fail-closed authorization:
   - Rejects malformed or non-article identifiers.
   - Rejects when signed out or onboarding incomplete (`isAuthorized == false`).
   - Rejects when `currentAccountID` is nil/empty.
   - Rejects when `indexedDomainIdentifier` belongs to a different account hash (`accountMismatch`).
   - Rejects when `articleID` is absent from the active account's authorized local library (`articleNotAuthorizedOrMissing`).
3. On `.allow`, routes strictly into existing SwiftUI article navigation (`store.selectedArticleID = matchedItem.id`, switching to Queue/iPad split detail as appropriate).
4. On `.deny`, blocks navigation cleanly without leaking private metadata and asynchronously invokes `CoreSpotlightIndexService.pruneStaleSpotlightItem(identifier:)` so iOS removes the stale Spotlight result.

### 4. Bounded Batch Indexing & `#30` Performance Budgets

1. **Zero MainActor Blocking**: `CoreSpotlightIndexService` is a Swift 6 `actor` executing all `CSSearchableIndex` work asynchronously off the MainActor. Scroll, gesture, launch, and SwiftUI `View.body` hot paths NEVER perform synchronous Spotlight I/O.
2. **Coalesced Debouncing**: Rapid metadata updates and imports coalesce by `uniqueIdentifier` in a debounced background queue (`350ms` default) before writing.
3. **Bounded Batches & Payload Caps**:
   - `maxBatchSize = 50` items per `indexSearchableItems(_:)` call, with `Task.checkCancellation()` + `Task.yield()` between batches so 500–2,000+ article libraries never spike CPU, memory, or disk writes (`#30` hang/CPU/disk-write budgets).
   - `maxTotalIndexedItems = 2_000` per full re-index pass.
   - `maxTitleLength = 200`, `maxSnippetLength = 500`, `maxKeywordCount = 12` (`<= 48` chars each), `maxAuthorCount = 5` (`<= 80` chars each).
   - Zero thumbnail network fetches or synchronous image decoding during Spotlight indexing.
4. **Graceful Unavailability**: Every `SystemSpotlightIndexClient` operation checks `CSSearchableIndex.isIndexingAvailable()` first and degrades to a silent no-op when Spotlight indexing is disabled by device policy, MDM, or unsupported simulator environments.
5. **Non-Transactional OS Index Assumption**: Core Spotlight is treated strictly as an eventually consistent, best-effort OS projection of GRDB state — never as a source of truth, never queried synchronously, and never assumed to complete synchronously.

### 5. Privacy Manifest (`PrivacyInfo.xcprivacy`) & Entitlements Audit

Audited `ios/Apps/ReaderPodApp/PrivacyInfo.xcprivacy` and `ios/Apps/ReaderPodApp/ReaderPodApp.entitlements`:
- **Zero new entitlements required**: On-device `CoreSpotlight` requires neither App Groups expansion nor Siri/App Intents entitlements.
- **Zero new `NSPrivacyCollectedDataTypes`**: All Spotlight indexing occurs exclusively on-device; nothing is transmitted off-device or linked for tracking.
- **Existing Required-Reason APIs sufficient**: Storing the scalar Spotlight opt-in booleans in `UserDefaults` is already declared under `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1`).

### 6. System Dictionary Verification Matrix (Shared with Issue `#47` / ADR-0047)

ReaderPod reuses Apple's native text selection **Look Up** (`UIMenu.Identifier.lookup` → `UIReferenceLibraryViewController`) across all TextKit 2 reader paragraphs (`TextKit2ParagraphView` + ADR-0047's `TextKit2SelectionMenuBuilder`). Zero custom dictionary service, zero third-party dictionary SDK, and zero extra word-selection instant translation popup are permitted.

| Case ID | Scenario | Track / Language | Expected Behavior | Automated / Manual Gate |
| :--- | :--- | :--- | :--- | :--- |
| `DICT-01` | Select English word in article prose | Original (`en`) | Selection menu preserves Apple `.lookup` ("Look Up") alongside Highlight / Note / Ask / Play from here / Copy; tapping Look Up opens system dictionary sheet. | Unit test (`CoreSpotlightIndexServiceTests` + `TextKit2NativeReaderTests`) + physical device QA |
| `DICT-02` | Select CJK term in Chinese article or bilingual translation | Original / Bilingual (`zh-Hans`) | System Look Up appears and resolves installed Chinese / bilingual system dictionaries without custom dictionary UI. | Unit test (`SystemDictionaryVerification`) + physical device QA |
| `DICT-03` | `UIReferenceLibraryViewController` API boundary | Any | `SystemDictionaryVerification.dictionaryHasNativeDefinition(for:)` delegates strictly to `UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm:)`; empty/whitespace returns `false` without throwing. | Unit test (`ReaderPodAppTests`) |
| `DICT-04` | Offline dictionary lookup | Airplane mode | System Look Up uses locally downloaded iOS dictionary assets with zero ReaderPod network traffic. | Physical device offline QA (`BLOCKED` on Linux/headless CI — never faked) |
| `DICT-05` | Negative non-goal guard | All | Built `UITextView` selection menu contains ZERO custom `"Dictionary"`, `"Define with ReaderPod"`, or `"Translate Selection"` / instant word-translation actions; zero custom dictionary service exists in codebase. | Automated unit test + architecture review |

## Explicit Non-Goals (Prohibited Scope)

The following are explicitly out of scope and prohibited by Issue `#51` and Epic `#28`:
- **ZERO App Intents / Siri / Shortcuts integration** (`import AppIntents`, `AppShortcutsProvider`, `NSUserActivity.isEligibleForPrediction = true`).
- **ZERO skeuomorphic page curl / pagination rewrite**.
- **ZERO extra word-selection instant translation popup**.
- **ZERO custom dictionary service or third-party dictionary database**.
- **ZERO replacement or regression of GRDB/SQLite FTS5 in-app search (`local_search_fts`)**.

## Verification Plan & Permanent Guards

1. **`ReaderPodCore` TSan Unit Suite (`CoreSpotlightIndexingPolicyTests.swift`)**:
   - Opt-in defaults (`false`/`false`), per-zone privacy filtering (standard articles vs. private Gmail/forwarded newsletters vs. private local PDF/EPUB/Markdown/HTML/TXT), hard exclusion of paywall/failed/queued/deleted/revoked/poisoned items.
   - Opaque SHA-256 account-scoped domain IDs (zero raw email/userId leakage, deterministic stability, cross-account uniqueness).
   - Deterministic `article:<id>` identifiers, `readerpod://article/<id>` URL round-tripping, path-traversal rejection, and fail-closed `canOpenSpotlightItem` / `evaluateOpenRequest` cross-account & signed-out verification.
   - Bounded batch chunking (`<= 50` items/batch, `<= 500`-char snippet cap, 500+ article library stress test) and every revocation/deletion lifecycle plan.
   - Concurrent Swift 6 TSan verification (`swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread`).
2. **`ReaderPodAppTests` (`CoreSpotlightIndexServiceTests.swift`)**:
   - Mock `SpotlightIndexClient` verifying availability no-op, debounced coalescing, generation-guarded immediate revocation (sign-out/delete beats racing upsert), bounded batch writes, `NSUserActivity` + `readerpod://article/<id>` authorized/unauthorized routing, GRDB FTS5 non-regression, and `SystemDictionaryVerification` `.lookup` preservation + zero custom dictionary assertions.
3. **Physical Device / Simulator Acceptance (macOS / iPhone / iPad — tracked honestly; never faked on Linux)**:
   - Real-device Spotlight search query, re-index, cold-start deep link, account switch, privacy toggle wipe, cache clear, offline search, 500+ item bounded batch timing (`#30` perf budget), and real-device iOS Look Up dictionary check.
