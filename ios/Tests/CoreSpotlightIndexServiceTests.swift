#if canImport(CoreSpotlight)
import CoreSpotlight
#endif
import Foundation
import os
import ReaderPodCore
@testable import ReaderPod
import Synchronization
import UIKit
import XCTest

// MARK: - Deterministic Mock Core Spotlight Client

private final class MockSpotlightIndexClient: SpotlightIndexClient {
    struct State: Sendable {
        var isIndexingAvailable: Bool
        var indexedBatches: [[SpotlightIndexDocument]] = []
        var deletedIdentifierBatches: [[String]] = []
        var deletedDomainBatches: [[String]] = []
        var deleteAllCallCount: Int = 0
        var activeDocumentsByID: [String: SpotlightIndexDocument] = [:]
        var shouldThrowOnNextWrite: Bool = false
    }

    enum MockError: Error {
        case simulatedFailure
    }

    private let state: Mutex<State>

    init(isIndexingAvailable: Bool = true) {
        self.state = Mutex(State(isIndexingAvailable: isIndexingAvailable))
    }

    var isIndexingAvailable: Bool {
        state.withLock { $0.isIndexingAvailable }
    }

    func setAvailable(_ available: Bool) {
        state.withLock { $0.isIndexingAvailable = available }
    }

    func snapshot() -> State {
        state.withLock { $0 }
    }

    func indexDocuments(_ documents: [SpotlightIndexDocument]) async throws {
        let shouldFail = state.withLock { s -> Bool in
            if s.shouldThrowOnNextWrite {
                s.shouldThrowOnNextWrite = false
                return true
            }
            s.indexedBatches.append(documents)
            for doc in documents {
                s.activeDocumentsByID[doc.uniqueIdentifier] = doc
            }
            return false
        }
        if shouldFail {
            throw MockError.simulatedFailure
        }
    }

    func deleteItems(withIdentifiers identifiers: [String]) async throws {
        state.withLock { s in
            s.deletedIdentifierBatches.append(identifiers)
            for id in identifiers {
                s.activeDocumentsByID.removeValue(forKey: id)
            }
        }
    }

    func deleteItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
        state.withLock { s in
            s.deletedDomainBatches.append(domainIdentifiers)
            let domainSet = Set(domainIdentifiers)
            s.activeDocumentsByID = s.activeDocumentsByID.filter { !domainSet.contains($0.value.domainIdentifier) }
        }
    }

    func deleteAllItems() async throws {
        state.withLock { s in
            s.deleteAllCallCount += 1
            s.activeDocumentsByID.removeAll()
        }
    }
}

// MARK: - Core Spotlight Service & System Dictionary Verification Tests (ADR-0051 / Issue #51)

final class CoreSpotlightIndexServiceTests: XCTestCase {

    private func makeCandidate(
        id: String = "item-1",
        articleID: String = "art-1",
        title: String = "Native Core Spotlight Architecture",
        canonicalURL: String = "https://example.org/spotlight",
        sourceDomain: String = "example.org",
        accessState: AccessState = .publicFull,
        importStatus: ImportStatus = .ready,
        summary: String = "Concise metadata summary for Spotlight search."
    ) -> SpotlightArticleCandidate {
        SpotlightArticleCandidate(
            id: id,
            articleID: articleID,
            title: title,
            authors: ["Grace Hopper"],
            sourceDomain: sourceDomain,
            canonicalURL: canonicalURL,
            sourceType: .web,
            tags: ["ios", "spotlight"],
            summary: summary,
            accessState: accessState,
            importStatus: importStatus
        )
    }

    // MARK: - 1. Availability Graceful No-Op

    func testUnavailableSpotlightIndexDegradesGracefullyAsNoOp() async {
        let client = MockSpotlightIndexClient(isIndexingAvailable: false)
        let settingsStore = InMemorySpotlightSettingsStore(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true)
        )
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            debounceDuration: .milliseconds(5)
        )

        let report = await service.reindexLibrary(
            candidates: [makeCandidate()],
            accountID: "acct-A",
            isAuthorized: true
        )

        XCTAssertFalse(report.isAvailable)
        XCTAssertFalse(report.hadClientError)
        XCTAssertEqual(report.indexedItemsCount, 0)
        XCTAssertTrue(client.snapshot().indexedBatches.isEmpty)
        XCTAssertEqual(client.snapshot().deleteAllCallCount, 0)
    }

    // MARK: - 2. Debounced Coalescing, Bounded Batching & Immediate Revocation

    func testDebouncedUpsertCoalescesUpdatesAndImmediateSignOutCancelsPendingWrites() async {
        let client = MockSpotlightIndexClient(isIndexingAvailable: true)
        let settingsStore = InMemorySpotlightSettingsStore(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true)
        )
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            debounceDuration: .milliseconds(40)
        )

        // Rapid updates to the same article coalesce into a single write.
        await service.enqueueArticleUpsert(
            makeCandidate(articleID: "art-1", title: "Draft Title"),
            accountID: "acct-A",
            isAuthorized: true
        )
        await service.enqueueArticleUpsert(
            makeCandidate(articleID: "art-1", title: "Final Title"),
            accountID: "acct-A",
            isAuthorized: true
        )
        let pendingBeforeFlush = await service.pendingUpsertCount()
        XCTAssertEqual(pendingBeforeFlush, 1)

        let flushReport = await service.flushPendingWork()
        XCTAssertEqual(flushReport.indexedItemsCount, 1)
        XCTAssertEqual(client.snapshot().activeDocumentsByID["article:art-1"]?.title, "Final Title")

        // Queue another upsert, then immediately sign out BEFORE debounce fires —
        // generation guard must cancel the pending write and wipe the index.
        await service.enqueueArticleUpsert(
            makeCandidate(articleID: "art-2", title: "Should Never Be Indexed After Sign Out"),
            accountID: "acct-A",
            isAuthorized: true
        )
        let signOutReport = await service.handleSignOut(previousAccountID: "acct-A")
        XCTAssertTrue(signOutReport.didDeleteAll)

        // Wait past debounce window to prove cancelled upsert never resurrects art-2.
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)
        let domainAfterSignOut = await service.currentIndexedDomainIdentifier()
        XCTAssertNil(domainAfterSignOut)
    }

    func testOptOutAndAccountSwitchEnforceZeroCrossAccountLeakageAndBoundedBatches() async throws {
        let client = MockSpotlightIndexClient(isIndexingAvailable: true)
        let settingsStore = InMemorySpotlightSettingsStore()
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            limits: SpotlightIndexingLimits(maxBatchSize: 50, maxSnippetLength: 500),
            debounceDuration: .milliseconds(5)
        )

        // Start opted out -> reindex wipes & writes 0 items
        let initialReport = await service.reindexLibrary(
            candidates: [makeCandidate(articleID: "a-1")],
            accountID: "acct-A",
            isAuthorized: true
        )
        XCTAssertEqual(initialReport.indexedItemsCount, 0)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)

        // Opt in with 115 public articles + 2 private newsletters -> only 115 indexed in [50, 50, 15]
        var accountACandidates: [SpotlightArticleCandidate] = (0..<115).map { idx in
            makeCandidate(id: "a-\(idx)", articleID: "a-\(idx)", title: "Account A Article \(idx)")
        }
        accountACandidates.append(
            makeCandidate(
                id: "gmail-a-1",
                articleID: "gmail-a-1",
                title: "Account A Private Gmail",
                canonicalURL: "readerpod-mail://gmail/a-1"
            )
        )
        accountACandidates.append(
            makeCandidate(
                id: "pdf-a-1",
                articleID: "pdf-a-1",
                title: "Account A Confidential PDF",
                canonicalURL: "readerpod://local-pdf/a-1.pdf",
                sourceDomain: "local-pdf"
            )
        )

        let optInReport = await service.updateSettings(
            SpotlightPrivacySettings(isSpotlightIndexingEnabled: true, includePrivateNewslettersAndDocs: false),
            activeAccountID: "acct-A",
            isAuthorized: true,
            currentCandidates: accountACandidates
        )
        XCTAssertEqual(optInReport.indexedBatchesCount, 3)
        XCTAssertEqual(optInReport.indexedItemsCount, 115)
        XCTAssertEqual(optInReport.excludedItemsCount, 2)
        XCTAssertEqual(client.snapshot().indexedBatches.map(\.count), [50, 50, 15])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:gmail-a-1"])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:pdf-a-1"])

        // Switch from Account A -> Account B: all Account A entries wiped, only Account B indexed
        let accountBCandidates = [
            makeCandidate(id: "b-1", articleID: "b-1", title: "Account B Essay")
        ]
        let switchReport = await service.handleAccountSwitch(
            previousAccountID: "acct-A",
            newAccountID: "acct-B",
            isAuthorized: true,
            newCandidates: accountBCandidates
        )
        XCTAssertTrue(switchReport.didDeleteAll)
        XCTAssertEqual(switchReport.indexedItemsCount, 1)
        XCTAssertEqual(Set(client.snapshot().activeDocumentsByID.keys), ["article:b-1"])
        let domainB = try XCTUnwrap(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-B"))
        let indexedDomain = await service.currentIndexedDomainIdentifier()
        XCTAssertEqual(indexedDomain, domainB)

        // Single article delete + cache clear + opt-out toggle
        let deleteReport = await service.deleteArticle(canonicalID: "b-1")
        XCTAssertEqual(deleteReport.deletedItemsCount, 1)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)

        // Re-index then clear cache -> wiped clean
        _ = await service.reindexLibrary(candidates: accountBCandidates, accountID: "acct-B", isAuthorized: true)
        XCTAssertEqual(client.snapshot().activeDocumentsByID.count, 1)
        let cacheReport = await service.handleCacheCleared(activeAccountID: "acct-B", isAuthorized: true)
        XCTAssertTrue(cacheReport.didDeleteAll)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)

        // Access downgrade on update (public -> paywall) auto-deletes prior Spotlight item
        _ = await service.reindexLibrary(candidates: accountBCandidates, accountID: "acct-B", isAuthorized: true)
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:b-1"])
        await service.enqueueArticleUpsert(
            makeCandidate(id: "b-1", articleID: "b-1", title: "Account B Essay", accessState: .paywallPreview),
            accountID: "acct-B",
            isAuthorized: true
        )
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:b-1"])

        // Opt-out wipes everything and persists disabled preference
        let optOutReport = await service.updateSettings(
            SpotlightPrivacySettings(isSpotlightIndexingEnabled: false, includePrivateNewslettersAndDocs: false),
            activeAccountID: "acct-B",
            isAuthorized: true,
            currentCandidates: accountBCandidates
        )
        XCTAssertTrue(optOutReport.didDeleteAll)
        XCTAssertFalse(settingsStore.loadSettings().isSpotlightIndexingEnabled)
    }

    // MARK: - 3. CSSearchableItem Construction & Native NSUserActivity / URL Routing

    #if canImport(CoreSpotlight) && canImport(UniformTypeIdentifiers)
    func testMakeSearchableItemPopulatesBoundedMetadataWithoutPII() throws {
        let policy = CoreSpotlightIndexingPolicy(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true)
        )
        let candidate = makeCandidate(
            id: "item-42",
            articleID: "art-42",
            title: "Understanding Apple Core Spotlight",
            summary: String(repeating: "Detailed reading summary. ", count: 40)
        )
        guard case .eligible(let doc) = policy.evaluate(
            candidate,
            accountID: "alice.private@example.com",
            isAuthorized: true
        ) else {
            return XCTFail("Expected candidate to be eligible")
        }

        let searchableItem = SystemSpotlightIndexClient.makeSearchableItem(from: doc)
        XCTAssertEqual(searchableItem.uniqueIdentifier,
                       SpotlightSystemItemKey.encode("article:art-42", domain: doc.domainIdentifier))
        XCTAssertTrue(searchableItem.domainIdentifier?.hasPrefix("app.readerpod.spotlight.") == true)
        XCTAssertFalse(searchableItem.domainIdentifier?.localizedCaseInsensitiveContains("alice") == true)
        XCTAssertEqual(searchableItem.attributeSet.title, "Understanding Apple Core Spotlight")
        XCTAssertEqual(searchableItem.attributeSet.contentURL?.absoluteString, "readerpod://article/art-42")
        XCTAssertLessThanOrEqual(searchableItem.attributeSet.contentDescription?.count ?? 0, 500)
        XCTAssertEqual(searchableItem.attributeSet.authorNames, ["Grace Hopper"])
    }
    #endif

    func testSpotlightNSUserActivityAndDeepLinkRouterVerifyAccountAuthorization() throws {
        let domainA = try XCTUnwrap(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-A"))
        let activity = NSUserActivity(activityType: SpotlightActivityRouter.searchableItemActivityType)
        activity.userInfo = [SpotlightActivityRouter.searchableItemActivityIdentifierKey: "article:art-42"]
        // Strict privacy & non-goal check: local Spotlight activities never opt into Apple's public web index.
        XCTAssertFalse(activity.isEligibleForPublicIndexing)

        let allowed = SpotlightActivityRouter.resolveNavigationTarget(
            from: activity,
            currentAccountID: "acct-A",
            isAuthorized: true,
            indexedDomainIdentifier: domainA,
            authorizedArticleIDs: ["art-42"]
        )
        XCTAssertEqual(
            allowed,
            .openArticle(
                articleID: "art-42",
                deepLinkURL: try XCTUnwrap(URL(string: "readerpod://article/art-42"))
            )
        )

        // Signed-out user -> denied & returns stale identifier for cleanup
        let deniedSignedOut = SpotlightActivityRouter.resolveNavigationTarget(
            from: activity,
            currentAccountID: "acct-A",
            isAuthorized: false,
            indexedDomainIdentifier: domainA,
            authorizedArticleIDs: ["art-42"]
        )
        XCTAssertEqual(deniedSignedOut, .denied(reason: .unauthenticated, staleSpotlightIdentifier: "article:art-42"))

        // Different signed-in account -> denied (cross-account protection)
        let deniedCrossAccount = SpotlightActivityRouter.resolveNavigationTarget(
            from: activity,
            currentAccountID: "acct-B",
            isAuthorized: true,
            indexedDomainIdentifier: domainA,
            authorizedArticleIDs: ["art-42"]
        )
        XCTAssertEqual(deniedCrossAccount, .denied(reason: .accountMismatch, staleSpotlightIdentifier: "article:art-42"))

        // Unrelated NSUserActivity type (e.g. web browsing) -> notHandled
        let unrelated = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        XCTAssertEqual(
            SpotlightActivityRouter.resolveNavigationTarget(
                from: unrelated,
                currentAccountID: "acct-A",
                isAuthorized: true,
                indexedDomainIdentifier: domainA,
                authorizedArticleIDs: ["art-42"]
            ),
            .notHandled
        )

        // Direct readerpod://article/<id> URL uses identical authorization path
        let articleURL = try XCTUnwrap(URL(string: "readerpod://article/art-42"))
        XCTAssertEqual(
            SpotlightActivityRouter.resolveNavigationTarget(
                from: articleURL,
                currentAccountID: "acct-A",
                isAuthorized: true,
                indexedDomainIdentifier: domainA,
                authorizedArticleIDs: ["art-42"]
            ),
            .openArticle(articleID: "art-42", deepLinkURL: articleURL)
        )
        let saveURL = try XCTUnwrap(URL(string: "readerpod://save?url=https://example.org"))
        XCTAssertEqual(
            SpotlightActivityRouter.resolveNavigationTarget(
                from: saveURL,
                currentAccountID: "acct-A",
                isAuthorized: true,
                indexedDomainIdentifier: domainA,
                authorizedArticleIDs: ["art-42"]
            ),
            .notHandled
        )
    }

    func testPrivateContentOptOutRemovesOnlyPrivateItemsAndViewModelAdapterMatchesRouter() async {
        let client = MockSpotlightIndexClient(isIndexingAvailable: true)
        let settingsStore = InMemorySpotlightSettingsStore(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: true
            )
        )
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            debounceDuration: .milliseconds(5)
        )

        let publicRecord = LocalLibraryRecord(
            id: "lib-pub-1",
            articleID: "art-pub-1",
            canonicalURL: "https://example.org/open-essay",
            sourceDomain: "example.org",
            title: "Open Essay",
            accessState: "public_full",
            importStatus: "ready"
        )
        let gmailRecord = LocalLibraryRecord(
            id: "lib-gmail-1",
            articleID: "gmail-900",
            canonicalURL: "readerpod-mail://gmail/900",
            sourceDomain: "mail.google.com",
            title: "Private Newsletter",
            accessState: "authorized_full",
            importStatus: "ready"
        )
        let paywallRecord = LocalLibraryRecord(
            id: "lib-paywall-1",
            articleID: "art-paywall-1",
            canonicalURL: "https://example.org/locked",
            sourceDomain: "example.org",
            title: "Locked Preview",
            accessState: "paywall_preview",
            importStatus: "ready"
        )

        let publicVM = LibraryItemViewModel(from: publicRecord, blocks: [], transcriptSegments: [])
        let gmailVM = LibraryItemViewModel(from: gmailRecord, blocks: [], transcriptSegments: [])
        let paywallVM = LibraryItemViewModel(from: paywallRecord, blocks: [], transcriptSegments: [])
        let allVMs = [publicVM, gmailVM, paywallVM]
        let candidates = allVMs.map(CoreSpotlightIndexService.makeCandidate(from:))

        let initialReport = await service.reindexLibrary(
            candidates: candidates,
            accountID: "acct-A",
            isAuthorized: true
        )
        XCTAssertEqual(initialReport.indexedItemsCount, 2)
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-pub-1"])
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:gmail-900"])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:art-paywall-1"])

        // Turn OFF private newsletters & local docs -> deletes ONLY gmail-900, keeps art-pub-1
        let toggleOffReport = await service.updateSettings(
            SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: false
            ),
            activeAccountID: "acct-A",
            isAuthorized: true,
            currentCandidates: candidates
        )
        XCTAssertFalse(toggleOffReport.didDeleteAll)
        XCTAssertEqual(toggleOffReport.deletedItemsCount, 1)
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:gmail-900"])
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-pub-1"])

        // Authorized IDs exclude paywall items; resolveLibraryItemID maps canonical articleID -> LibraryItemViewModel.id
        let authorizedIDs = SpotlightActivityRouter.authorizedArticleIdentifiers(from: allVMs)
        XCTAssertTrue(authorizedIDs.contains("art-pub-1"))
        XCTAssertTrue(authorizedIDs.contains("lib-pub-1"))
        XCTAssertFalse(authorizedIDs.contains("art-paywall-1"))
        XCTAssertEqual(
            SpotlightActivityRouter.resolveLibraryItemID(for: "art-pub-1", in: allVMs),
            "lib-pub-1"
        )
        XCTAssertNil(SpotlightActivityRouter.resolveLibraryItemID(for: "art-nonexistent", in: allVMs))
    }

    // MARK: - 4. System Dictionary Verification Matrix (Aligned with Issue #47 / ADR-0047)

    @MainActor
    func testTextKit2SelectionMenuPreservesNativeLookupAndExcludesCustomDictionary() throws {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.text = "Core Spotlight complements local SQLite full-text search without replacing it."
        let range = NSRange(location: 5, length: 9) // "Spotlight"
        let coordinator = TextKit2ParagraphView.Coordinator()

        let builtMenu = try XCTUnwrap(
            coordinator.textView(
                textView,
                editMenuForTextIn: range,
                suggestedActions: SystemDictionaryVerification.makeStandardSuggestedSystemMenus()
            )
        )

        let audit = SystemDictionaryVerification.auditSelectionMenu(builtMenu)
        XCTAssertTrue(audit.isCompliant, "Selection menu must preserve native .lookup and exclude custom dictionary actions")
        XCTAssertTrue(audit.preservesNativeLookup, "Native Apple .lookup menu MUST be preserved")
        XCTAssertTrue(audit.preservesSystemShare, "Native Apple .share menu MUST be preserved")
        XCTAssertTrue(audit.filteredStandardEdit, "Horizontal .standardEdit strip should be replaced by vertical Copy row")
        XCTAssertTrue(audit.prohibitedActionTitles.isEmpty, "Prohibited custom dictionary/translation actions found: \(audit.prohibitedActionTitles)")
        XCTAssertTrue(audit.actionTitles.contains("Look Up"))
        XCTAssertTrue(audit.actionTitles.contains("Copy"))

        // Verify UIReferenceLibraryViewController bridge handles empty/whitespace safely without crashing.
        XCTAssertFalse(SystemDictionaryVerification.dictionaryHasNativeDefinition(for: ""))
        XCTAssertFalse(SystemDictionaryVerification.dictionaryHasNativeDefinition(for: "   \n "))
        // Invoke native API for English & CJK terms (simulator asset download state varies, so assert safe Bool return).
        _ = SystemDictionaryVerification.dictionaryHasNativeDefinition(for: "serendipity")
        _ = SystemDictionaryVerification.dictionaryHasNativeDefinition(for: "阅读")
    }

    // MARK: - 5. End-to-End ReaderPodAppStore Wiring, Deep-Link Auth & GRDB FTS5 Non-Regression

    @MainActor
    func testAppStoreSpotlightLifecycleDeepLinkAuthAndFTS5NonRegression() async throws {
        let client = MockSpotlightIndexClient(isIndexingAvailable: true)
        let settingsStore = InMemorySpotlightSettingsStore()
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            debounceDuration: .milliseconds(10)
        )

        let activeAccount = OSAllocatedUnfairLock<String?>(initialState: "acct-alpha")
        let db = try ReaderPodDatabase.inMemory()
        let publicRecord = LocalLibraryRecord(
            id: "lib-fts-1",
            articleID: "art-fts-1",
            canonicalURL: "https://example.org/sqlite-fts5-architecture",
            sourceDomain: "example.org",
            title: "SQLite FTS5 Offline Search Architecture",
            authorsText: "Donald Knuth",
            tagsText: "databases search",
            note: "FTS5 must remain primary in-app search.",
            accessState: "public_full",
            importStatus: "ready",
            cachedContentText: "Deterministic full-text indexing with GRDB and WAL mode."
        )
        let privateNewsletterRecord = LocalLibraryRecord(
            id: "gmail-sec-1",
            articleID: "gmail-sec-1",
            canonicalURL: "readerpod-mail://gmail/sec-1",
            sourceDomain: "mail.google.com",
            title: "Private Board Briefing",
            accessState: "authorized_full",
            importStatus: "ready"
        )
        let localP1EPUBRecord = LocalLibraryRecord(
            id: "lib-p1-epub",
            articleID: "p1-epub-1",
            canonicalURL: "https://local.getreaderpod.app/p1-epub-1",
            sourceDomain: "epub.local",
            title: "Confidential Local EPUB",
            tagsText: "epub p1-import",
            accessState: "authorized_full",
            importStatus: "ready"
        )
        let secondPublicRecord = LocalLibraryRecord(
            id: "lib-fts-2",
            articleID: "art-fts-2",
            canonicalURL: "https://example.org/second-essay",
            sourceDomain: "example.org",
            title: "Second Public Essay",
            accessState: "public_full",
            importStatus: "ready"
        )

        try db.upsert(publicRecord)
        try db.upsert(privateNewsletterRecord)
        try db.upsert(localP1EPUBRecord)
        try db.upsert(secondPublicRecord)

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true,
            spotlightIndexService: service,
            spotlightAccountIDProvider: { activeAccount.withLock { $0 } }
        )
        store.isAuthenticated = true
        let alpha = LiveServicesManager.ProductReadLease(subject: "acct-alpha", session: "alpha-1", generation: 1)
        let beta = LiveServicesManager.ProductReadLease(subject: "acct-beta", session: "beta-1", generation: 2)
        store.spotlightLeaseProvider = { activeAccount.withLock { $0 == "acct-alpha" ? alpha : ($0 == "acct-beta" ? beta : nil) } }
        store.acceptSpotlightOwnedItems(store.items, for: alpha)

        // 1. Default state: Spotlight OFF (0 indexed), GRDB FTS5 search works immediately.
        XCTAssertFalse(store.isSpotlightIndexingEnabled)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)
        XCTAssertEqual(store.searchResults(for: "FTS5").map(\.id), ["lib-fts-1"])

        // 2. Opt into Spotlight (private content still OFF) -> indexes ONLY 2 public items, never private Gmail or local EPUB.
        let optInReport = await store.setSpotlightPrivacySettings(enabled: true, includePrivateContent: false)
        XCTAssertEqual(optInReport.indexedItemsCount, 2)
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-fts-1"])
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:gmail-sec-1"])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:p1-epub-1"])

        // 3. A verified current-account refresh updates metadata; warm persistence cannot.
        store.setTags(["swift6", "spotlight"], for: "lib-fts-1")
        _ = await store.flushSpotlightIndexing()
        XCTAssertFalse(client.snapshot().activeDocumentsByID["article:art-fts-1"]?.keywords.contains("swift6") == true)
        let metadataRefresh = try XCTUnwrap(store.acceptSpotlightOwnedItems(store.items, for: alpha))
        await metadataRefresh.value
        _ = await store.flushSpotlightIndexing()
        XCTAssertTrue(
            client.snapshot().activeDocumentsByID["article:art-fts-1"]?.keywords.contains("swift6") == true
        )

        // 4. Authorized Spotlight continuation & readerpod://article/<id> route into store.selectedArticleID.
        let alphaDomain = try XCTUnwrap(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: alpha.subject))
        let betaDomain = try XCTUnwrap(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: beta.subject))
        let alphaResultID = SpotlightSystemItemKey.encode("article:art-fts-1", domain: alphaDomain)
        let openResult = await store.handleSpotlightIdentifier(alphaResultID)
        XCTAssertEqual(
            openResult,
            .openArticle(
                articleID: "lib-fts-1",
                deepLinkURL: try XCTUnwrap(URL(string: "readerpod://article/art-fts-1"))
            )
        )
        XCTAssertEqual(store.selectedArticleID, "lib-fts-1")

        // 5. Cross-account deep link (active account changed to acct-beta while domain is acct-alpha) -> denied & pruned!
        store.selectedArticleID = nil
        activeAccount.withLock { $0 = "acct-beta" }
        let crossAccountURL = try XCTUnwrap(URL(string: "readerpod://article/art-fts-1"))
        let deniedResult = await store.handleSpotlightDeepLinkURL(crossAccountURL)
        XCTAssertEqual(
            deniedResult,
            .denied(reason: .accountMismatch, staleSpotlightIdentifier: "article:art-fts-1")
        )
        XCTAssertNil(store.selectedArticleID)
        // An ordinary URL must not prune an index result with no Spotlight provenance.
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-fts-1"])

        // Real reconciliation of warm A data on a direct switch and when the
        // first active B launch sees the old persisted A Spotlight domain.
        for previous in ["acct-alpha", nil] as [String?] {
            _ = await service.reindexLibrary(
                candidates: store.items.map(CoreSpotlightIndexService.makeCandidate(from:)),
                accountID: "acct-alpha",
                isAuthorized: true
            )
            XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])
            let replacement = try XCTUnwrap(store.scheduleSpotlightAccountReconciliation(
                previousAccountID: previous, currentAccountID: "acct-beta", isAuthorized: true
            ))
            await replacement.value
            let replacementReport = await service.lastReport()
            XCTAssertEqual(replacementReport.deletedDomainsCount, 1)
            XCTAssertEqual(replacementReport.indexedItemsCount, 0,
                           "A local row is not proof that the newly active account owns it")
            XCTAssertNil(client.snapshot().activeDocumentsByID["article:art-fts-1"])
            XCTAssertNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])
            let staleOpen = await store.handleSpotlightIdentifier("article:art-fts-2")
            XCTAssertEqual(staleOpen, .denied(reason: .articleNotAuthorizedOrMissing, staleSpotlightIdentifier: nil))
            XCTAssertNil(store.selectedArticleID)
        }

        // No index is not proof that the warm database belongs to B.
        let absentDomain = await service.currentIndexedDomainIdentifier()
        XCTAssertNil(absentDomain)
        XCTAssertTrue(store.items.contains { $0.id == "lib-fts-2" })
        let coldStart = try XCTUnwrap(store.scheduleSpotlightAccountReconciliation(
            previousAccountID: nil, currentAccountID: "acct-beta", isAuthorized: true
        ))
        await coldStart.value
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)
        let afterColdStart = await service.currentIndexedDomainIdentifier()
        XCTAssertNil(afterColdStart)

        // B toggling both public and private indexing cannot relabel the retained A cache.
        _ = await store.setSpotlightPrivacySettings(enabled: false, includePrivateContent: false)
        _ = await store.setSpotlightPrivacySettings(enabled: true, includePrivateContent: false)
        _ = await store.setSpotlightPrivacySettings(enabled: true, includePrivateContent: true)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)
        store.acceptSpotlightOwnedItems(store.items, for: alpha)
        let staleSettingsOpen = await store.handleSpotlightIdentifier("article:art-fts-2")
        XCTAssertEqual(staleSettingsOpen, .denied(reason: .articleNotAuthorizedOrMissing, staleSpotlightIdentifier: nil))

        // An existing B index remains usable when B has its own Library item.
        let betaDB = try ReaderPodDatabase.inMemory()
        try betaDB.upsert(LocalLibraryRecord(
            id: "lib-beta", articleID: "art-beta", canonicalURL: "https://example.org/beta",
            sourceDomain: "example.org", title: "Beta Article", accessState: "public_full", importStatus: "ready"
        ))
        try betaDB.upsert(LocalLibraryRecord(
            id: "lib-beta-shared", articleID: "art-fts-1", canonicalURL: "https://example.org/sqlite-fts5-architecture",
            sourceDomain: "example.org", title: "Beta's saved copy", accessState: "public_full", importStatus: "ready"
        ))
        let betaStore = ReaderPodAppStore(
            database: betaDB, seedItems: [], apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightIndexService: service, spotlightAccountIDProvider: { activeAccount.withLock { $0 } }
        )
        betaStore.isAuthenticated = true
        betaStore.spotlightLeaseProvider = { beta }
        betaStore.acceptSpotlightOwnedItems(betaStore.items, for: beta)
        _ = await service.reindexLibrary(
            candidates: betaStore.items.map(CoreSpotlightIndexService.makeCandidate(from:)),
            accountID: "acct-beta", isAuthorized: true
        )
        let matching = try XCTUnwrap(betaStore.scheduleSpotlightAccountReconciliation(
            previousAccountID: nil, currentAccountID: "acct-beta", isAuthorized: true
        ))
        await matching.value
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-beta"])
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])
        let betaResultID = SpotlightSystemItemKey.encode("article:art-beta", domain: betaDomain)
        let betaOpen = await betaStore.handleSpotlightIdentifier(betaResultID)
        XCTAssertEqual(betaOpen, .openArticle(
            articleID: "lib-beta", deepLinkURL: try XCTUnwrap(URL(string: "readerpod://article/art-beta"))
        ))

        betaStore.selectedArticleID = nil
        let oldAResult = await betaStore.handleSpotlightIdentifier(alphaResultID)
        XCTAssertEqual(oldAResult, .denied(reason: .accountMismatch, staleSpotlightIdentifier: nil))
        XCTAssertNil(betaStore.selectedArticleID)
        let sharedBResult = SpotlightSystemItemKey.encode("article:art-fts-1", domain: betaDomain)
        let sharedOpen = await betaStore.handleSpotlightIdentifier(sharedBResult)
        XCTAssertEqual(sharedOpen, .openArticle(articleID: "lib-beta-shared",
            deepLinkURL: try XCTUnwrap(URL(string: "readerpod://article/art-fts-1"))))

        // Restore acct-alpha & re-index for delete / clear / signOut checks.
        activeAccount.withLock { $0 = "acct-alpha" }
        store.acceptSpotlightOwnedItems(store.items, for: alpha)
        _ = await service.reindexLibrary(
            candidates: store.items.map(CoreSpotlightIndexService.makeCandidate(from:)),
            accountID: "acct-alpha",
            isAuthorized: true
        )
        XCTAssertNotNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])

        // 6. Single article delete removes item from Spotlight immediately.
        store.deleteItem("lib-fts-2")
        for _ in 0..<40 {
            if client.snapshot().activeDocumentsByID["article:art-fts-2"] == nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(client.snapshot().activeDocumentsByID["article:art-fts-2"])

        // 7. Clear Spotlight Index wipes Spotlight while GRDB FTS5 search remains 100% intact!
        let clearReport = await store.clearSpotlightIndex()
        XCTAssertEqual(clearReport.deletedDomainsCount, 1)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)
        XCTAssertEqual(store.searchResults(for: "FTS5").map(\.id), ["lib-fts-1"])

        // 8. Sign-out wipes Spotlight AND resets opt-in flags to fail-closed false so next account never inherits opt-in.
        await store.signOut()
        XCTAssertFalse(store.isSpotlightIndexingEnabled)
        XCTAssertFalse(store.includePrivateSpotlightContent)
        XCTAssertFalse(settingsStore.loadSettings().isSpotlightIndexingEnabled)
        XCTAssertTrue(client.snapshot().activeDocumentsByID.isEmpty)

        // Signed-out Spotlight tap must be denied cleanly without mutating selectedArticleID.
        let signedOutTap = await store.handleSpotlightIdentifier("article:art-fts-1")
        XCTAssertEqual(
            signedOutTap,
            .denied(reason: .unauthenticated, staleSpotlightIdentifier: nil)
        )
        XCTAssertNil(store.selectedArticleID)
    }

    // MARK: - 6. Actor Reentrancy Regression: Concurrent Delete & Private Opt-Out Never Resurrect

    func testConcurrentDeleteAndPrivateOptOutDuringMultiBatchReindexNeverResurrectItems() async {
        final class SuspendingSpotlightClient: SpotlightIndexClient {
            struct State: Sendable {
                var activeDocumentsByID: [String: SpotlightIndexDocument] = [:]
                var firstBatchStarted = false
                var batchWriteCount = 0
                var waitForFirstBatchContinuation: CheckedContinuation<Void, Never>?
                var releaseFirstBatchContinuation: CheckedContinuation<Void, Never>?
            }

            private let state = Mutex(State())
            private let scoped: Bool
            init(scoped: Bool = false) { self.scoped = scoped }
            var isIndexingAvailable: Bool { true }

            func waitUntilFirstBatchSuspended() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let alreadyStarted = state.withLock { s -> Bool in
                        if s.firstBatchStarted { return true }
                        s.waitForFirstBatchContinuation = continuation
                        return false
                    }
                    if alreadyStarted {
                        continuation.resume()
                    }
                }
            }

            func releaseFirstBatch() {
                let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
                    let c = s.releaseFirstBatchContinuation
                    s.releaseFirstBatchContinuation = nil
                    return c
                }
                continuation?.resume()
            }

            func activeIDs() -> Set<String> {
                state.withLock { Set($0.activeDocumentsByID.keys) }
            }

            func indexDocuments(_ documents: [SpotlightIndexDocument]) async throws {
                let shouldSuspend = state.withLock { s -> Bool in
                    s.batchWriteCount += 1
                    return s.batchWriteCount == 1
                }
                if shouldSuspend {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
                            s.firstBatchStarted = true
                            s.releaseFirstBatchContinuation = continuation
                            let w = s.waitForFirstBatchContinuation
                            s.waitForFirstBatchContinuation = nil
                            return w
                        }
                        waiter?.resume()
                    }
                }
                state.withLock { s in
                    for doc in documents {
                        let key = scoped
                            ? SpotlightSystemItemKey.encode(doc.uniqueIdentifier, domain: doc.domainIdentifier)
                            : doc.uniqueIdentifier
                        s.activeDocumentsByID[key] = doc
                    }
                }
            }

            func deleteItems(withIdentifiers identifiers: [String]) async throws {
                state.withLock { s in
                    for id in identifiers {
                        s.activeDocumentsByID.removeValue(forKey: id)
                    }
                }
            }

            func deleteDocuments(_ documents: [SpotlightIndexDocument]) async throws {
                let keys = documents.map { doc in
                    scoped ? SpotlightSystemItemKey.encode(doc.uniqueIdentifier, domain: doc.domainIdentifier)
                        : doc.uniqueIdentifier
                }
                try await deleteItems(withIdentifiers: keys)
            }

            func deleteItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
                let domainSet = Set(domainIdentifiers)
                state.withLock { s in
                    s.activeDocumentsByID = s.activeDocumentsByID.filter { !domainSet.contains($0.value.domainIdentifier) }
                }
            }

            func deleteAllItems() async throws {
                state.withLock { $0.activeDocumentsByID.removeAll() }
            }
        }

        let client = SuspendingSpotlightClient()
        let settingsStore = InMemorySpotlightSettingsStore(
            settings: SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: true
            )
        )
        // Batch size = 2 so 4 items split into 2 batches:
        // Batch 1: [pub-keep, pub-del-b1], Batch 2: [pub-del-b2, gmail-private-b2]
        let service = CoreSpotlightIndexService(
            client: client,
            settingsStore: settingsStore,
            limits: SpotlightIndexingLimits(maxBatchSize: 2),
            debounceDuration: .milliseconds(5)
        )

        let candidates = [
            makeCandidate(id: "pub-keep", articleID: "pub-keep", title: "Keep Me"),
            makeCandidate(id: "pub-del-b1", articleID: "pub-del-b1", title: "Deleted During Batch 1"),
            makeCandidate(id: "pub-del-b2", articleID: "pub-del-b2", title: "Deleted Before Batch 2"),
            makeCandidate(
                id: "gmail-private-b2",
                articleID: "gmail-private-b2",
                title: "Private Gmail Opted Out Mid-Reindex",
                canonicalURL: "readerpod-mail://gmail/private-b2"
            )
        ]

        let reindexTask = Task {
            await service.reindexLibrary(candidates: candidates, accountID: "acct-race", isAuthorized: true)
        }

        // Wait until Batch 1 is suspended mid-write inside client.indexDocuments(_:).
        await client.waitUntilFirstBatchSuspended()

        // While Batch 1 is in flight, concurrently delete pub-del-b1 (in-flight!),
        // delete pub-del-b2 (queued for Batch 2!), AND turn OFF private newsletters/docs!
        _ = await service.deleteArticles(canonicalIDs: ["pub-del-b1", "pub-del-b2"])
        _ = await service.updateSettings(
            SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: true,
                includePrivateNewslettersAndDocs: false
            ),
            activeAccountID: "acct-race",
            isAuthorized: true,
            currentCandidates: candidates
        )

        // Release Batch 1 and let reindex finish.
        client.releaseFirstBatch()
        _ = await reindexTask.value

        // ONLY pub-keep may remain; neither deleted item nor private newsletter may resurrect!
        XCTAssertEqual(client.activeIDs(), ["article:pub-keep"])

        // A and B both save the same article. Finish B's queued index operation before
        // releasing the suspended A operation; A cleanup must not erase B.
        let scoped = SuspendingSpotlightClient(scoped: true)
        let scopedService = CoreSpotlightIndexService(client: scoped, settingsStore: InMemorySpotlightSettingsStore(
            settings: SpotlightPrivacySettings(isSpotlightIndexingEnabled: true, includePrivateNewslettersAndDocs: false)
        ))
        let active = OSAllocatedUnfairLock(initialState: "acct-A")
        let shared = [makeCandidate(id: "shared", articleID: "shared", title: "Shared Article")]
        let aWrite = Task {
            await scopedService.indexVerifiedLibrary(shared, accountID: "acct-A") {
                active.withLock { $0 == "acct-A" }
            }
        }
        await scoped.waitUntilFirstBatchSuspended()
        active.withLock { $0 = "acct-B" }
        if let oldDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-A") {
            _ = await scopedService.clearIndexedDomain(oldDomain)
        }
        let staleQueued = await scopedService.indexVerifiedLibrary(shared, accountID: "acct-A") {
            active.withLock { $0 == "acct-A" }
        }
        XCTAssertEqual(staleQueued.indexedItemsCount, 0)
        let bWrite = await scopedService.indexVerifiedLibrary(shared, accountID: "acct-B") {
            active.withLock { $0 == "acct-B" }
        }
        XCTAssertEqual(bWrite.indexedItemsCount, 1)
        scoped.releaseFirstBatch()
        let completedA = await aWrite.value
        XCTAssertEqual(completedA.indexedItemsCount, 0)
        let betaDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "acct-B") ?? ""
        XCTAssertEqual(scoped.activeIDs(), [SpotlightSystemItemKey.encode("article:shared", domain: betaDomain)])
    }

    func testTimedOutNativeWriteDoesNotScrubNewerSameAccountResult() async throws {
        let writes = SpotlightNativeWrites()
        let pending = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
        let deletions = OSAllocatedUnfairLock<[String]>(initialState: [])
        let account = try XCTUnwrap(CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: "same-account"))
        let shared = SpotlightSystemItemKey.encode("article:shared", domain: account)
        let oldOnly = SpotlightSystemItemKey.encode("article:old-only", domain: account)
        let old = UUID()
        let newer = UUID()

        do {
            try await SystemSpotlightIndexClient.runWithBoundedTimeout(.milliseconds(25), onLateSuccess: {
                writes.finish(old, keys: [shared, oldOnly]) { keys in deletions.withLock { $0.append(contentsOf: keys) } }
            }) { finish in
                writes.submit(old, keys: [shared, oldOnly]) { pending.withLock { $0 = finish } }
            }
            XCTFail("The old operation must time out before the newer submission")
        } catch {
            XCTAssertEqual(error as? SpotlightClientError, .timedOut)
        }
        try await SystemSpotlightIndexClient.runWithBoundedTimeout(.seconds(1)) { finish in
            writes.submit(newer, keys: [shared]) { finish(nil) }
        }
        writes.finish(newer, keys: [shared])
        let releaseOld = try XCTUnwrap(pending.withLock { $0 })
        releaseOld(nil)
        releaseOld(nil)
        XCTAssertEqual(deletions.withLock { $0 }, [oldOnly],
                       "Only the timed-out submission's unsuperseded physical key may be scrubbed")
    }

    func testBoundedSpotlightXPCTimeoutPreventsIndefiniteStallAndDoubleResume() async throws {
        // 1. Hung XPC callback times out cleanly and late callback firing afterwards is safely ignored.
        let lateCallback = OSAllocatedUnfairLock<(@Sendable ((any Error)?) -> Void)?>(initialState: nil)
        let lateCleanupCount = OSAllocatedUnfairLock(initialState: 0)
        do {
            try await SystemSpotlightIndexClient.runWithBoundedTimeout(.milliseconds(25), onLateSuccess: {
                lateCleanupCount.withLock { $0 += 1 }
            }) { finish in
                lateCallback.withLock { $0 = finish }
            }
            XCTFail("Expected hung Spotlight XPC operation to throw SpotlightClientError.timedOut")
        } catch let error as SpotlightClientError {
            XCTAssertEqual(error, .timedOut)
        }
        // Invoking the late callback after timeout must be a safe no-op (no double-resume crash).
        let finishAfterTimeout = lateCallback.withLock { $0 }
        finishAfterTimeout?(nil)
        finishAfterTimeout?(nil)
        XCTAssertEqual(lateCleanupCount.withLock { $0 }, 1)

        // 2. Normal fast XPC completion succeeds without throwing.
        try await SystemSpotlightIndexClient.runWithBoundedTimeout(.seconds(2)) { finish in
            finish(nil)
        }
    }
}
