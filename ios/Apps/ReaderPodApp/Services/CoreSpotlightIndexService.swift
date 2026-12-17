#if canImport(CoreSpotlight)
import CoreSpotlight
#endif
import Foundation
import os
import ReaderPodCore
import Synchronization
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// MARK: - Testable Core Spotlight Client Boundary

/// Narrow, `Sendable` wrapper over Apple's native `CSSearchableIndex` API.
/// Keeps `CSSearchableItem` / `CSSearchableItemAttributeSet` construction strictly inside
/// the concrete system client so non-`Sendable` Objective-C objects never cross Swift 6 actor boundaries.
public protocol SpotlightIndexClient: Sendable {
    var isIndexingAvailable: Bool { get }
    func indexDocuments(_ documents: [SpotlightIndexDocument]) async throws
    func deleteItems(withIdentifiers identifiers: [String]) async throws
    func deleteItems(withDomainIdentifiers domainIdentifiers: [String]) async throws
    func deleteAllItems() async throws
    func deleteDocuments(_ documents: [SpotlightIndexDocument]) async throws
    func deleteScopedItems(_ identifiers: [String], domain: String) async throws
}

public extension SpotlightIndexClient {
    func deleteDocuments(_ documents: [SpotlightIndexDocument]) async throws {
        try await deleteItems(withIdentifiers: documents.map(\.uniqueIdentifier))
    }

    func deleteScopedItems(_ identifiers: [String], domain: String) async throws {
        try await deleteItems(withIdentifiers: identifiers)
    }
}

/// The system key is distinct from the stable article identifier and does not contain a raw account ID.
enum SpotlightSystemItemKey {
    static let prefix = "readerpod-spotlight-v2:"

    static func encode(_ articleIdentifier: String, domain: String) -> String {
        prefix + domain + ":" + articleIdentifier
    }

    static func decode(_ key: String) -> (domain: String, articleIdentifier: String)? {
        guard key.hasPrefix(prefix) else { return nil }
        let parts = key.dropFirst(prefix.count).split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              CoreSpotlightIndexingPolicy.canonicalArticleID(fromSpotlightIdentifier: String(parts[1])) != nil else {
            return nil
        }
        return (String(parts[0]), String(parts[1]))
    }
}

/// Error surfaced when an on-device Core Spotlight XPC call stalls past its bounded budget.
public enum SpotlightClientError: Error, Equatable, Sendable {
    case timedOut
}

/// A timeout is not cancellation. Associate late compensation with the exact submission, never a later write.
final class SpotlightNativeWrites: Sendable {
    private let latest = Mutex<[String: UUID]>([:])

    func submit(_ ticket: UUID, keys: [String], send: () -> Void) {
        latest.withLock { current in
            for key in keys { current[key] = ticket }
            send()
        }
    }

    func finish(_ ticket: UUID, keys: [String], cleanup: ([String]) -> Void = { _ in }) {
        latest.withLock { current in
            let owned = keys.filter { current[$0] == ticket }
            for key in owned { current.removeValue(forKey: key) }
            // Ordering the submission and cleanup dispatch under the same lock ensures a
            // newer submission already handed to Core Spotlight will not be scrubbed.
            if !owned.isEmpty { cleanup(owned) }
        }
    }
}

/// Production client backed by Apple's on-device `CSSearchableIndex.default()`.
/// Always guards every call with `CSSearchableIndex.isIndexingAvailable()` for graceful no-op
/// when Spotlight indexing is restricted or unavailable, and enforces a bounded XPC timeout
/// so a stalled `corespotlightd` daemon can never lock UI or actor tasks indefinitely.
public struct SystemSpotlightIndexClient: SpotlightIndexClient {
    public let xpcTimeout: Duration
    private let writes = SpotlightNativeWrites()

    public init(xpcTimeout: Duration = .seconds(5)) {
        self.xpcTimeout = xpcTimeout
    }

    public var isIndexingAvailable: Bool {
        #if canImport(CoreSpotlight)
        CSSearchableIndex.isIndexingAvailable()
        #else
        false
        #endif
    }

    public func indexDocuments(_ documents: [SpotlightIndexDocument]) async throws {
        #if canImport(CoreSpotlight) && canImport(UniformTypeIdentifiers)
        guard isIndexingAvailable, !documents.isEmpty else { return }
        let submittedKeys = documents.map {
            SpotlightSystemItemKey.encode($0.uniqueIdentifier, domain: $0.domainIdentifier)
        }
        let ticket = UUID()
        do {
            try await Self.runWithBoundedTimeout(xpcTimeout, onLateSuccess: {
                // An inline native callback must not reenter the submission lock.
                Task {
                    writes.finish(ticket, keys: submittedKeys) { stillOwned in
                        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: stillOwned) { _ in }
                    }
                }
            }) { finish in
                let searchableItems = documents.map(Self.makeSearchableItem(from:))
                writes.submit(ticket, keys: submittedKeys) {
                    CSSearchableIndex.default().indexSearchableItems(searchableItems) { error in
                        finish(error)
                    }
                }
            }
            writes.finish(ticket, keys: submittedKeys)
        } catch {
            if (error as? SpotlightClientError) != .timedOut {
                writes.finish(ticket, keys: submittedKeys)
            }
            throw error
        }
        #endif
    }

    public func deleteItems(withIdentifiers identifiers: [String]) async throws {
        #if canImport(CoreSpotlight)
        guard isIndexingAvailable, !identifiers.isEmpty else { return }
        try await Self.runWithBoundedTimeout(xpcTimeout) { finish in
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers) { error in
                finish(error)
            }
        }
        #endif
    }

    public func deleteDocuments(_ documents: [SpotlightIndexDocument]) async throws {
        try await deleteItems(withIdentifiers: documents.map {
            SpotlightSystemItemKey.encode($0.uniqueIdentifier, domain: $0.domainIdentifier)
        })
    }

    public func deleteScopedItems(_ identifiers: [String], domain: String) async throws {
        // Include the legacy keys only for normal cleanup; v2 B cannot share those keys with v2 A.
        try await deleteItems(withIdentifiers: identifiers + identifiers.map {
            SpotlightSystemItemKey.encode($0, domain: domain)
        })
    }

    public func deleteItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
        #if canImport(CoreSpotlight)
        guard isIndexingAvailable, !domainIdentifiers.isEmpty else { return }
        try await Self.runWithBoundedTimeout(xpcTimeout) { finish in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: domainIdentifiers) { error in
                finish(error)
            }
        }
        #endif
    }

    public func deleteAllItems() async throws {
        #if canImport(CoreSpotlight)
        guard isIndexingAvailable else { return }
        try await Self.runWithBoundedTimeout(xpcTimeout) { finish in
            CSSearchableIndex.default().deleteAllSearchableItems { error in
                finish(error)
            }
        }
        #endif
    }

    /// Executes an Objective-C completion-handler XPC call with a single-resume `OSAllocatedUnfairLock<Bool>` guard
    /// and a bounded timeout so hung daemon callbacks never stall indefinitely or double-resume.
    internal static func runWithBoundedTimeout(
        _ timeout: Duration,
        onLateSuccess: (@Sendable () -> Void)? = nil,
        operation: (@escaping @Sendable ((any Error)?) -> Void) -> Void
    ) async throws {
        enum CompletionState: Equatable, Sendable { case pending, timedOut, finished }
        let completion = OSAllocatedUnfairLock(initialState: CompletionState.pending)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let timeoutTask = Task {
                if timeout > .zero {
                    try? await Task.sleep(for: timeout)
                }
                let shouldResume = completion.withLock { state -> Bool in
                    guard state == .pending else { return false }
                    state = .timedOut
                    return true
                }
                if shouldResume {
                    continuation.resume(throwing: SpotlightClientError.timedOut)
                }
            }
            operation { error in
                timeoutTask.cancel()
                let previous = completion.withLock { state -> CompletionState in
                    let previous = state
                    state = .finished
                    return previous
                }
                if previous == .timedOut, error == nil { onLateSuccess?() }
                guard previous == .pending else { return }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    #if canImport(CoreSpotlight) && canImport(UniformTypeIdentifiers)
    /// Converts a bounded, privacy-minimized `SpotlightIndexDocument` into a native `CSSearchableItem`.
    /// Never performs network or synchronous disk thumbnail I/O and never enables Siri/Shortcuts prediction.
    public static func makeSearchableItem(from document: SpotlightIndexDocument) -> CSSearchableItem {
        let contentType: UTType = switch document.contentKind {
        case .podcast: .audio
        case .video: .audiovisualContent
        case .document: .content
        case .article, .newsletter: .text
        }
        let attributeSet = CSSearchableItemAttributeSet(contentType: contentType)
        attributeSet.title = document.title
        attributeSet.displayName = document.title
        if !document.snippet.isEmpty {
            attributeSet.contentDescription = document.snippet
        }
        if !document.authors.isEmpty {
            attributeSet.authorNames = document.authors
        }
        if !document.keywords.isEmpty {
            attributeSet.keywords = document.keywords
        }
        attributeSet.contentURL = document.deepLinkURL
        attributeSet.contentCreationDate = document.contentDate
        attributeSet.contentModificationDate = document.updatedAt

        let item = CSSearchableItem(
            uniqueIdentifier: SpotlightSystemItemKey.encode(document.uniqueIdentifier, domain: document.domainIdentifier),
            domainIdentifier: document.domainIdentifier,
            attributeSet: attributeSet
        )
        if let expirationDate = document.expirationDate {
            item.expirationDate = expirationDate
        }
        return item
    }
    #endif
}

// MARK: - Scalar Privacy Settings Store

/// Persists only tiny scalar Spotlight opt-in flags and the opaque SHA-256 account domain hash
/// (strictly `< 128` bytes total, compliant with AGENTS.md D3 & PrivacyInfo.xcprivacy CA92.1).
public protocol SpotlightSettingsStore: Sendable {
    func loadSettings() -> SpotlightPrivacySettings
    func saveSettings(_ settings: SpotlightPrivacySettings)
    func loadIndexedDomainIdentifier() -> String?
    func saveIndexedDomainIdentifier(_ domainIdentifier: String?)
}

/// `UserDefaults`-backed scalar store (`suiteName: nil` uses `.standard`).
public struct UserDefaultsSpotlightSettingsStore: SpotlightSettingsStore {
    public let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private func resolvedDefaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return UserDefaults.standard
    }

    public func loadSettings() -> SpotlightPrivacySettings {
        let defaults = resolvedDefaults()
        return SpotlightPrivacySettings(
            isSpotlightIndexingEnabled: defaults.bool(forKey: SpotlightPrivacySettings.enabledDefaultsKey),
            includePrivateNewslettersAndDocs: defaults.bool(forKey: SpotlightPrivacySettings.includePrivateContentDefaultsKey)
        )
    }

    public func saveSettings(_ settings: SpotlightPrivacySettings) {
        let defaults = resolvedDefaults()
        defaults.set(settings.isSpotlightIndexingEnabled, forKey: SpotlightPrivacySettings.enabledDefaultsKey)
        defaults.set(settings.includePrivateNewslettersAndDocs, forKey: SpotlightPrivacySettings.includePrivateContentDefaultsKey)
    }

    public func loadIndexedDomainIdentifier() -> String? {
        resolvedDefaults().string(forKey: SpotlightPrivacySettings.indexedAccountDomainDefaultsKey)
    }

    public func saveIndexedDomainIdentifier(_ domainIdentifier: String?) {
        let defaults = resolvedDefaults()
        if let domainIdentifier, !domainIdentifier.isEmpty {
            defaults.set(domainIdentifier, forKey: SpotlightPrivacySettings.indexedAccountDomainDefaultsKey)
        } else {
            defaults.removeObject(forKey: SpotlightPrivacySettings.indexedAccountDomainDefaultsKey)
        }
    }
}

/// Thread-safe in-memory settings store for isolated unit tests.
public final class InMemorySpotlightSettingsStore: SpotlightSettingsStore {
    private struct State: Sendable {
        var settings: SpotlightPrivacySettings
        var indexedDomainIdentifier: String?
    }

    private let state: Mutex<State>

    public init(
        settings: SpotlightPrivacySettings = SpotlightPrivacySettings(),
        indexedDomainIdentifier: String? = nil
    ) {
        self.state = Mutex(State(settings: settings, indexedDomainIdentifier: indexedDomainIdentifier))
    }

    public func loadSettings() -> SpotlightPrivacySettings {
        state.withLock { $0.settings }
    }

    public func saveSettings(_ settings: SpotlightPrivacySettings) {
        state.withLock { $0.settings = settings }
    }

    public func loadIndexedDomainIdentifier() -> String? {
        state.withLock { $0.indexedDomainIdentifier }
    }

    public func saveIndexedDomainIdentifier(_ domainIdentifier: String?) {
        state.withLock { $0.indexedDomainIdentifier = domainIdentifier }
    }
}

// MARK: - Execution Telemetry Report

/// Structured summary returned by `CoreSpotlightIndexService` operations for diagnostics & tests.
public struct SpotlightExecutionReport: Equatable, Sendable {
    public static let empty = SpotlightExecutionReport(
        isAvailable: true,
        didDeleteAll: false,
        deletedDomainsCount: 0,
        deletedItemsCount: 0,
        indexedBatchesCount: 0,
        indexedItemsCount: 0,
        excludedItemsCount: 0,
        hadClientError: false
    )

    public let isAvailable: Bool
    public let didDeleteAll: Bool
    public let deletedDomainsCount: Int
    public let deletedItemsCount: Int
    public let indexedBatchesCount: Int
    public let indexedItemsCount: Int
    public let excludedItemsCount: Int
    public let hadClientError: Bool

    public init(
        isAvailable: Bool,
        didDeleteAll: Bool,
        deletedDomainsCount: Int,
        deletedItemsCount: Int,
        indexedBatchesCount: Int,
        indexedItemsCount: Int,
        excludedItemsCount: Int,
        hadClientError: Bool
    ) {
        self.isAvailable = isAvailable
        self.didDeleteAll = didDeleteAll
        self.deletedDomainsCount = deletedDomainsCount
        self.deletedItemsCount = deletedItemsCount
        self.indexedBatchesCount = indexedBatchesCount
        self.indexedItemsCount = indexedItemsCount
        self.excludedItemsCount = excludedItemsCount
        self.hadClientError = hadClientError
    }
}

// MARK: - Background Debounced Core Spotlight Service Actor

/// Debounced, generation-guarded background `actor` managing Apple Core Spotlight indexing
/// without ever blocking the MainActor or scroll hot paths (ADR-0051, Issue #51, `#30`).
///
/// Key invariants:
/// - Upserts coalesce in a debounced background queue and write in bounded batches (`<= 50`).
/// - Revocations, deletions, sign-outs, account switches, opt-outs, and cache clears execute
///   immediately, increment a monotonic `generation` counter, and cancel pending upserts so
///   racing writes can NEVER re-insert revoked/deleted/cross-account data.
/// - GRDB/SQLite FTS5 remains the sole primary in-app search engine; Core Spotlight is strictly
///   an asynchronous, eventually consistent OS search projection.
public actor CoreSpotlightIndexService {
    public static let shared = CoreSpotlightIndexService()

    private let client: any SpotlightIndexClient
    private let settingsStore: any SpotlightSettingsStore
    private let debounceDuration: Duration
    private let logger = Logger(subsystem: "app.readerpod.ios", category: "CoreSpotlight")

    private var policy: CoreSpotlightIndexingPolicy
    private var indexedDomainIdentifier: String?
    private var generation: UInt64 = 0
    private var mutationSequence: UInt64 = 0
    private var deleteSequenceByID: [String: UInt64] = [:]
    private var privateOptOutSequence: UInt64 = 0
    private var pendingUpserts: [String: SpotlightIndexDocument] = [:]
    private var pendingUpsertOrder: [String] = []
    private var pendingDebounceTask: Task<Void, Never>?
    private var lastExecutionReport: SpotlightExecutionReport = .empty

    public init(
        client: any SpotlightIndexClient = SystemSpotlightIndexClient(),
        settingsStore: any SpotlightSettingsStore = UserDefaultsSpotlightSettingsStore(),
        limits: SpotlightIndexingLimits = .default,
        debounceDuration: Duration = .milliseconds(350)
    ) {
        self.client = client
        self.settingsStore = settingsStore
        self.debounceDuration = debounceDuration
        self.policy = CoreSpotlightIndexingPolicy(
            settings: settingsStore.loadSettings(),
            limits: limits
        )
        self.indexedDomainIdentifier = settingsStore.loadIndexedDomainIdentifier()
    }

    // MARK: - State Inspection

    public func currentSettings() -> SpotlightPrivacySettings {
        policy.settings
    }

    public func currentPolicy() -> CoreSpotlightIndexingPolicy {
        policy
    }

    public func currentIndexedDomainIdentifier() -> String? {
        indexedDomainIdentifier
    }

    public func pendingUpsertCount() -> Int {
        pendingUpserts.count
    }

    public func lastReport() -> SpotlightExecutionReport {
        lastExecutionReport
    }

    // MARK: - Opt-In Settings Transitions

    /// Updates user privacy settings and immediately applies the corresponding Spotlight sync/wipe plan.
    @discardableResult
    public func updateSettings(
        _ newSettings: SpotlightPrivacySettings,
        activeAccountID: String?,
        isAuthorized: Bool,
        currentCandidates: [SpotlightArticleCandidate],
        isCurrent: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> SpotlightExecutionReport {
        if let isCurrent, !(await isCurrent()) { return .empty }
        let scope = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: activeAccountID)
        let previousSettings = policy.settings
        policy.settings = newSettings
        settingsStore.saveSettings(newSettings)

        // Turning Spotlight OFF -> immediate complete wipe
        if !newSettings.isSpotlightIndexingEnabled {
            if isCurrent != nil {
                guard let scope else { return .empty }
                return await clearIndexedDomain(scope, isCurrent: isCurrent)
            }
            return await executePlan(policy.plan(for: .optOutToggled))
        }

        // Turning Spotlight ON from OFF -> full bounded re-index of eligible items
        if !previousSettings.isSpotlightIndexingEnabled {
            if let scope, let activeAccountID, let isCurrent {
                _ = await clearIndexedDomain(scope, isCurrent: isCurrent)
                return await indexVerifiedLibrary(currentCandidates, accountID: activeAccountID, isCurrent: isCurrent)
            }
            return await executePlan(
                policy.plan(
                    for: .fullLibraryReindex(
                        candidates: currentCandidates,
                        accountID: activeAccountID,
                        isAuthorized: isAuthorized
                    )
                ), isCurrent: isCurrent
            )
        }

        // Turning private newsletters/docs OFF while Spotlight remains ON -> immediate targeted removal
        if previousSettings.includePrivateNewslettersAndDocs && !newSettings.includePrivateNewslettersAndDocs {
            mutationSequence &+= 1
            privateOptOutSequence = mutationSequence
            let privatePendingIDs = pendingUpserts.values
                .filter { $0.zone.requiresPrivateContentOptIn }
                .map(\.uniqueIdentifier)
            for id in privatePendingIDs {
                pendingUpserts.removeValue(forKey: id)
            }
            if !privatePendingIDs.isEmpty {
                let pendingSet = Set(privatePendingIDs)
                pendingUpsertOrder.removeAll { pendingSet.contains($0) }
            }
            let privateIDs = currentCandidates
                .filter { CoreSpotlightIndexingPolicy.classifyZone(for: $0).requiresPrivateContentOptIn }
                .map(\.canonicalItemID)
            if let scope, let activeAccountID, let isCurrent {
                _ = await clearIndexedDomain(scope, isCurrent: isCurrent)
                return await indexVerifiedLibrary(currentCandidates, accountID: activeAccountID, isCurrent: isCurrent)
            }
            return await executePlan(policy.plan(for: .privateContentOptOut(privateItemIDs: privateIDs)))
        }

        // Turning private newsletters/docs ON while Spotlight is already ON -> bounded upsert of private items
        if !previousSettings.includePrivateNewslettersAndDocs && newSettings.includePrivateNewslettersAndDocs {
            let privateCandidates = currentCandidates.filter {
                CoreSpotlightIndexingPolicy.classifyZone(for: $0).requiresPrivateContentOptIn
            }
            var docs: [SpotlightIndexDocument] = []
            var excluded = 0
            for candidate in privateCandidates {
                switch policy.evaluate(candidate, accountID: activeAccountID, isAuthorized: isAuthorized) {
                case .eligible(let doc):
                    docs.append(doc)
                case .excluded:
                    excluded += 1
                }
            }
            let batches = policy.chunkIntoBatches(docs)
            return await executePlan(
                SpotlightSyncPlan(upsertBatches: batches, excludedCount: excluded), isCurrent: isCurrent
            )
        }

        return .empty
    }

    // MARK: - Debounced Incremental Updates

    /// Coalesces eligible article saves/metadata updates into the debounced background queue.
    /// If the updated article transitioned to an excluded state (e.g. paywall, failed, deleted,
    /// revoked, or private opt-out), immediately purges its prior Spotlight entry.
    public func enqueueArticleUpsert(
        _ candidate: SpotlightArticleCandidate,
        accountID: String?,
        isAuthorized: Bool
    ) async {
        let plan = policy.plan(
            for: .articleUpdated(
                candidate: candidate,
                accountID: accountID,
                isAuthorized: isAuthorized
            )
        )

        if !plan.itemIdentifiersToDelete.isEmpty {
            _ = await executePlan(plan)
            return
        }

        guard let document = plan.upsertBatches.first?.first else {
            return
        }

        if pendingUpserts[document.uniqueIdentifier] == nil {
            pendingUpsertOrder.append(document.uniqueIdentifier)
        }
        pendingUpserts[document.uniqueIdentifier] = document
        scheduleDebouncedFlushLocked()
    }

    /// Coalesces multiple article upserts (e.g. RSS feed refresh or sync delta) off the MainActor.
    public func enqueueArticleBatch(
        _ candidates: [SpotlightArticleCandidate],
        accountID: String?,
        isAuthorized: Bool
    ) async {
        guard !candidates.isEmpty else { return }

        var identifiersToDelete: [String] = []
        for candidate in candidates {
            let plan = policy.plan(
                for: .articleUpdated(
                    candidate: candidate,
                    accountID: accountID,
                    isAuthorized: isAuthorized
                )
            )
            if !plan.itemIdentifiersToDelete.isEmpty {
                identifiersToDelete.append(contentsOf: plan.itemIdentifiersToDelete)
            } else if let doc = plan.upsertBatches.first?.first {
                if pendingUpserts[doc.uniqueIdentifier] == nil {
                    pendingUpsertOrder.append(doc.uniqueIdentifier)
                }
                pendingUpserts[doc.uniqueIdentifier] = doc
            }
        }

        if !identifiersToDelete.isEmpty {
            _ = await executePlan(SpotlightSyncPlan(itemIdentifiersToDelete: identifiersToDelete))
        }

        if !pendingUpserts.isEmpty {
            scheduleDebouncedFlushLocked()
        }
    }

    /// Immediately flushes any pending debounced upserts in bounded batches (`<= 50`).
    @discardableResult
    public func flushPendingWork() async -> SpotlightExecutionReport {
        pendingDebounceTask?.cancel()
        pendingDebounceTask = nil
        return await flushPendingUpsertsIfGenerationMatches(generation)
    }

    // MARK: - Immediate Revocation, Deletion & Lifecycle Hooks

    @discardableResult
    public func deleteArticle(canonicalID: String) async -> SpotlightExecutionReport {
        await executePlan(policy.plan(for: .articleDeleted(canonicalID: canonicalID)))
    }

    @discardableResult
    public func deleteArticles(canonicalIDs: [String]) async -> SpotlightExecutionReport {
        await executePlan(policy.plan(for: .articlesBulkDeleted(canonicalIDs: canonicalIDs)))
    }

    @discardableResult
    public func handleSignOut(previousAccountID: String?) async -> SpotlightExecutionReport {
        await executePlan(policy.plan(for: .signOut(previousAccountID: previousAccountID)))
    }

    @discardableResult
    public func handleAccountDeletion(previousAccountID: String?) async -> SpotlightExecutionReport {
        await executePlan(policy.plan(for: .accountDeletion(previousAccountID: previousAccountID)))
    }

    @discardableResult
    public func handleAccountSwitch(
        previousAccountID: String?,
        newAccountID: String?,
        isAuthorized: Bool,
        newCandidates: [SpotlightArticleCandidate]
    ) async -> SpotlightExecutionReport {
        await executePlan(
            policy.plan(
                for: .accountSwitch(
                    previousAccountID: previousAccountID,
                    newAccountID: newAccountID,
                    isAuthorized: isAuthorized,
                    newCandidates: newCandidates
                )
            )
        )
    }

    @discardableResult
    public func handleCacheCleared(
        activeAccountID: String?,
        isAuthorized: Bool,
        rebuildCandidates: [SpotlightArticleCandidate] = []
    ) async -> SpotlightExecutionReport {
        await executePlan(
            policy.plan(
                for: .cacheCleared(
                    activeAccountID: activeAccountID,
                    isAuthorized: isAuthorized,
                    rebuildCandidates: rebuildCandidates
                )
            )
        )
    }

    @discardableResult
    public func handleEntitlementRevoked(
        affectedCanonicalIDs: [String],
        clearEntireAccountDomain: Bool = false,
        accountID: String? = nil
    ) async -> SpotlightExecutionReport {
        await executePlan(
            policy.plan(
                for: .entitlementRevoked(
                    affectedCanonicalIDs: affectedCanonicalIDs,
                    clearEntireAccountDomain: clearEntireAccountDomain,
                    accountID: accountID
                )
            )
        )
    }

    @discardableResult
    public func reindexLibrary(
        candidates: [SpotlightArticleCandidate],
        accountID: String?,
        isAuthorized: Bool
    ) async -> SpotlightExecutionReport {
        await executePlan(
            policy.plan(
                for: .fullLibraryReindex(
                    candidates: candidates,
                    accountID: accountID,
                    isAuthorized: isAuthorized
                )
            )
        )
    }

    /// User-scoped mutations do not clear a different account's index.
    @discardableResult
    func clearIndexedDomain(
        _ domain: String,
        isCurrent: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> SpotlightExecutionReport {
        if let isCurrent, !(await isCurrent()) { return .empty }
        // Known-scope teardown never resets the account-independent settings or B's work.
        let identifiers = Set(pendingUpserts.values.filter { $0.domainIdentifier == domain }.map(\.uniqueIdentifier))
        for id in identifiers { pendingUpserts.removeValue(forKey: id) }
        pendingUpsertOrder.removeAll { identifiers.contains($0) }
        guard client.isIndexingAvailable else { return .empty }
        do {
            try await client.deleteItems(withDomainIdentifiers: [domain])
        } catch {
            logger.error("Core Spotlight scoped domain cleanup failed")
            return .empty
        }
        if indexedDomainIdentifier == domain {
            indexedDomainIdentifier = nil
            settingsStore.saveIndexedDomainIdentifier(nil)
        }
        let report = SpotlightExecutionReport(isAvailable: true, didDeleteAll: false, deletedDomainsCount: 1,
            deletedItemsCount: 0, indexedBatchesCount: 0, indexedItemsCount: 0, excludedItemsCount: 0,
            hadClientError: false)
        if indexedDomainIdentifier == nil { lastExecutionReport = report }
        return report
    }

    @discardableResult
    func indexVerifiedLibrary(
        _ candidates: [SpotlightArticleCandidate], accountID: String,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async -> SpotlightExecutionReport {
        let plan = policy.plan(for: .fullLibraryReindex(
            candidates: candidates, accountID: accountID, isAuthorized: true
        ))
        return await executePlan(SpotlightSyncPlan(upsertBatches: plan.upsertBatches,
            excludedCount: plan.excludedCount, exclusionCounts: plan.exclusionCounts), isCurrent: isCurrent)
    }

    func deleteVerifiedArticles(
        _ ids: [String], domain: String, isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async {
        _ = await executePlan(policy.plan(for: .articlesBulkDeleted(canonicalIDs: ids)),
                              deleteScope: domain, isCurrent: isCurrent)
    }

    /// Removes a stale or unauthorized Spotlight item identifier discovered on incoming `NSUserActivity`.
    public func pruneStaleSpotlightItem(identifier: String) async {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = await executePlan(SpotlightSyncPlan(itemIdentifiersToDelete: [trimmed]))
    }

    // MARK: - Plan Execution Engine

    @discardableResult
    public func executePlan(
        _ plan: SpotlightSyncPlan,
        deleteScope: String? = nil,
        isCurrent: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> SpotlightExecutionReport {
        if let isCurrent, !(await isCurrent()) { return .empty }
        if plan.shouldDeleteAll {
            generation &+= 1
            mutationSequence &+= 1
            deleteSequenceByID.removeAll()
            pendingDebounceTask?.cancel()
            pendingDebounceTask = nil
            pendingUpserts.removeAll()
            pendingUpsertOrder.removeAll()
        } else if !plan.domainIdentifiersToDelete.isEmpty {
            generation &+= 1
            mutationSequence &+= 1
            deleteSequenceByID.removeAll()
            pendingDebounceTask?.cancel()
            pendingDebounceTask = nil
            pendingUpserts.removeAll()
            pendingUpsertOrder.removeAll()
        } else if !plan.itemIdentifiersToDelete.isEmpty {
            mutationSequence &+= 1
            let deleteSeq = mutationSequence
            let deleteSet = Set(plan.itemIdentifiersToDelete)
            if deleteSequenceByID.count + deleteSet.count > 4_096 {
                deleteSequenceByID.removeAll(keepingCapacity: true)
            }
            for id in deleteSet {
                let scopedID = deleteScope.map { SpotlightSystemItemKey.encode(id, domain: $0) } ?? id
                deleteSequenceByID[scopedID] = deleteSeq
                if deleteScope == nil || pendingUpserts[id]?.domainIdentifier == deleteScope {
                    pendingUpserts.removeValue(forKey: id)
                }
            }
            pendingUpsertOrder.removeAll { deleteSet.contains($0) && pendingUpserts[$0] == nil }
        }

        let opGeneration = generation
        let planStartSequence = mutationSequence

        guard client.isIndexingAvailable else {
            if plan.shouldDeleteAll {
                indexedDomainIdentifier = nil
                settingsStore.saveIndexedDomainIdentifier(nil)
            } else if let currentDomain = indexedDomainIdentifier,
                      plan.domainIdentifiersToDelete.contains(currentDomain) {
                indexedDomainIdentifier = nil
                settingsStore.saveIndexedDomainIdentifier(nil)
            }
            let unavailableReport = SpotlightExecutionReport(
                isAvailable: false,
                didDeleteAll: false,
                deletedDomainsCount: 0,
                deletedItemsCount: 0,
                indexedBatchesCount: 0,
                indexedItemsCount: 0,
                excludedItemsCount: plan.excludedCount,
                hadClientError: false
            )
            lastExecutionReport = unavailableReport
            return unavailableReport
        }

        var didDeleteAll = false
        var deletedDomainsCount = 0
        var deletedItemsCount = 0
        var indexedBatchesCount = 0
        var indexedItemsCount = 0
        var hadClientError = false

        if plan.shouldDeleteAll {
            do {
                try await client.deleteAllItems()
                didDeleteAll = true
                if opGeneration == generation {
                    indexedDomainIdentifier = nil
                    settingsStore.saveIndexedDomainIdentifier(nil)
                }
            } catch {
                hadClientError = true
                logger.error("Core Spotlight deleteAllItems failed: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            if !plan.domainIdentifiersToDelete.isEmpty {
                do {
                    try await client.deleteItems(withDomainIdentifiers: plan.domainIdentifiersToDelete)
                    deletedDomainsCount = plan.domainIdentifiersToDelete.count
                    if opGeneration == generation,
                       let currentDomain = indexedDomainIdentifier,
                       plan.domainIdentifiersToDelete.contains(currentDomain) {
                        indexedDomainIdentifier = nil
                        settingsStore.saveIndexedDomainIdentifier(nil)
                    }
                } catch {
                    hadClientError = true
                    logger.error("Core Spotlight deleteItems(withDomainIdentifiers:) failed: \(error.localizedDescription, privacy: .public)")
                }
            }

            if !plan.itemIdentifiersToDelete.isEmpty {
                let deleteChunks = policy.chunkIdentifiers(plan.itemIdentifiersToDelete)
                for chunk in deleteChunks {
                    if Task.isCancelled { break }
                    do {
                        if let deleteScope {
                            try await client.deleteScopedItems(chunk, domain: deleteScope)
                        } else {
                            try await client.deleteItems(withIdentifiers: chunk)
                        }
                        deletedItemsCount += chunk.count
                    } catch {
                        hadClientError = true
                        logger.error("Core Spotlight deleteItems(withIdentifiers:) failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }

        for batch in plan.upsertBatches {
            // Re-verify monotonic generation, opt-in state, and per-item deletion/private-opt-out sequence
            // before every batch write (actor reentrancy guard).
            if let isCurrent, !(await isCurrent()) { break }
            guard opGeneration == generation,
                  !Task.isCancelled,
                  policy.settings.isSpotlightIndexingEnabled else {
                break
            }
            let allowedBatch = batch.filter { doc in
                !isDocumentRevokedOrOptedOutLocked(doc, planStartSequence: planStartSequence)
            }
            guard !allowedBatch.isEmpty else { continue }
            do {
                try await client.indexDocuments(allowedBatch)
                let stillCurrent = if let isCurrent { await isCurrent() } else { true }
                if !stillCurrent || opGeneration != generation || !policy.settings.isSpotlightIndexingEnabled {
                    try? await client.deleteDocuments(allowedBatch)
                    break
                }
                let racingRevoked = allowedBatch.filter {
                    isDocumentRevokedOrOptedOutLocked($0, planStartSequence: planStartSequence)
                }
                if !racingRevoked.isEmpty {
                    try? await client.deleteDocuments(racingRevoked)
                }
                let survivingCount = allowedBatch.count - racingRevoked.count
                if survivingCount > 0 {
                    indexedBatchesCount += 1
                    indexedItemsCount += survivingCount
                    if let domainID = allowedBatch.first?.domainIdentifier {
                        indexedDomainIdentifier = domainID
                        settingsStore.saveIndexedDomainIdentifier(domainID)
                    }
                }
            } catch {
                hadClientError = true
                logger.error("Core Spotlight indexDocuments batch failed: \(error.localizedDescription, privacy: .public)")
            }
            await Task.yield()
        }

        let report = SpotlightExecutionReport(
            isAvailable: true,
            didDeleteAll: didDeleteAll,
            deletedDomainsCount: deletedDomainsCount,
            deletedItemsCount: deletedItemsCount,
            indexedBatchesCount: indexedBatchesCount,
            indexedItemsCount: indexedItemsCount,
            excludedItemsCount: plan.excludedCount,
            hadClientError: hadClientError
        )
        if opGeneration == generation {
            lastExecutionReport = report
        }
        return report
    }

    private func isDocumentRevokedOrOptedOutLocked(
        _ document: SpotlightIndexDocument,
        planStartSequence: UInt64
    ) -> Bool {
        let scopedID = SpotlightSystemItemKey.encode(document.uniqueIdentifier, domain: document.domainIdentifier)
        if max(deleteSequenceByID[scopedID] ?? 0, deleteSequenceByID[document.uniqueIdentifier] ?? 0) > planStartSequence {
            return true
        }
        if document.zone.requiresPrivateContentOptIn {
            if !policy.settings.includePrivateNewslettersAndDocs || privateOptOutSequence > planStartSequence {
                return true
            }
        }
        return false
    }

    // MARK: - Debounce Helpers

    private func scheduleDebouncedFlushLocked() {
        pendingDebounceTask?.cancel()
        let expectedGeneration = generation
        let delay = debounceDuration
        pendingDebounceTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            _ = await self.flushPendingUpsertsIfGenerationMatches(expectedGeneration)
        }
    }

    private func flushPendingUpsertsIfGenerationMatches(_ expectedGeneration: UInt64) async -> SpotlightExecutionReport {
        guard expectedGeneration == generation,
              policy.settings.isSpotlightIndexingEnabled,
              !pendingUpserts.isEmpty else {
            return .empty
        }

        let orderedDocs: [SpotlightIndexDocument] = pendingUpsertOrder.compactMap { pendingUpserts[$0] }
        pendingUpserts.removeAll()
        pendingUpsertOrder.removeAll()
        pendingDebounceTask = nil

        let batches = policy.chunkIntoBatches(orderedDocs)
        return await executePlan(SpotlightSyncPlan(upsertBatches: batches))
    }

    // MARK: - ViewModel Adapter

    /// Builds a privacy-evaluated `SpotlightArticleCandidate` from an in-memory `LibraryItemViewModel`.
    public nonisolated static func makeCandidate(from item: LibraryItemViewModel) -> SpotlightArticleCandidate {
        let firstProseSnippet = item.blocks
            .first { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .plainText ?? ""
        let resolvedImportStatus = ImportStatus(rawValue: item.importStatus) ?? .failed
        let fallbackSnippet = item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? firstProseSnippet
            : item.note

        return SpotlightArticleCandidate(
            id: item.id,
            articleID: item.articleID,
            title: item.title,
            authors: item.authors,
            sourceDomain: item.sourceDomain,
            canonicalURL: item.canonicalURL,
            sourceType: item.sourceType,
            tags: item.tags,
            summary: item.summary,
            snippet: fallbackSnippet,
            accessState: item.accessState,
            importStatus: resolvedImportStatus,
            savedVia: .manual,
            publishedAt: item.publishedAt,
            savedAt: item.savedAt,
            updatedAt: item.savedAt,
            isDeleted: false,
            isRevoked: false,
            isPrivateNewsletter: ReaderPodAppStore.isEmailNewsletterItem(item),
            isPrivateLocalDocument: false
        )
    }
}

// MARK: - Native NSUserActivity & URL Deep-Link Router (Zero App Intents / Shortcuts)

/// Result of resolving an incoming Core Spotlight `NSUserActivity` or `readerpod://article/<id>` URL.
public enum SpotlightDeepLinkResolution: Equatable, Sendable {
    /// Authorized article ready to route strictly into existing SwiftUI article navigation.
    case openArticle(articleID: String, deepLinkURL: URL)
    /// Authorization or validation failed; callers must block navigation and optionally prune stale Spotlight item.
    case denied(reason: SpotlightOpenDenialReason, staleSpotlightIdentifier: String?)
    /// Activity or URL does not target a Spotlight/article deep link.
    case notHandled
}

/// Synchronous, Swift 6-safe extractor & authorization router for Core Spotlight `NSUserActivity`
/// (`CSSearchableItemActionType` / `CSSearchableItemActivityIdentifier`) and `readerpod://article/<id>` URLs.
///
/// Explicitly excludes App Intents / Siri / Shortcuts integration (ADR-0051, Issue #51).
public enum SpotlightActivityRouter {
    /// Apple's canonical Core Spotlight continuation activity type (`com.apple.corespotlightitem`).
    public static var searchableItemActivityType: String {
        #if canImport(CoreSpotlight)
        CSSearchableItemActionType
        #else
        "com.apple.corespotlightitem"
        #endif
    }

    /// Apple's canonical userInfo key holding `CSSearchableItem.uniqueIdentifier`.
    public static var searchableItemActivityIdentifierKey: String {
        #if canImport(CoreSpotlight)
        CSSearchableItemActivityIdentifier
        #else
        "kCSSearchableItemActivityIdentifier"
        #endif
    }

    /// Synchronously extracts the Spotlight `uniqueIdentifier` from an `NSUserActivity`
    /// without ever sending non-`Sendable` `NSUserActivity` across actor boundaries.
    public static func extractSpotlightIdentifier(from userActivity: NSUserActivity) -> String? {
        guard userActivity.activityType == searchableItemActivityType,
              let raw = userActivity.userInfo?[searchableItemActivityIdentifierKey] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Validates an incoming Core Spotlight `NSUserActivity` against active account authorization
    /// before routing into existing SwiftUI article navigation.
    public static func resolveNavigationTarget(
        from userActivity: NSUserActivity,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String?,
        authorizedArticleIDs: Set<String>?,
        policy: CoreSpotlightIndexingPolicy = CoreSpotlightIndexingPolicy()
    ) -> SpotlightDeepLinkResolution {
        guard userActivity.activityType == searchableItemActivityType else {
            return .notHandled
        }
        guard let identifier = extractSpotlightIdentifier(from: userActivity) else {
            return .denied(reason: .invalidIdentifier, staleSpotlightIdentifier: nil)
        }
        switch policy.evaluateOpenRequest(
            identifier: identifier,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorized,
            indexedDomainIdentifier: indexedDomainIdentifier,
            authorizedArticleIDs: authorizedArticleIDs
        ) {
        case .allow(let articleID, let deepLinkURL):
            return .openArticle(articleID: articleID, deepLinkURL: deepLinkURL)
        case .deny(let reason):
            return .denied(reason: reason, staleSpotlightIdentifier: identifier)
        }
    }

    /// Validates an incoming `readerpod://article/<id>` URL using the same fail-closed authorization policy.
    public static func resolveNavigationTarget(
        from url: URL,
        currentAccountID: String?,
        isAuthorized: Bool,
        indexedDomainIdentifier: String?,
        authorizedArticleIDs: Set<String>?,
        policy: CoreSpotlightIndexingPolicy = CoreSpotlightIndexingPolicy()
    ) -> SpotlightDeepLinkResolution {
        guard url.scheme?.lowercased() == CoreSpotlightIndexingPolicy.deepLinkScheme,
              url.host?.lowercased() == CoreSpotlightIndexingPolicy.deepLinkHost else {
            return .notHandled
        }
        switch policy.evaluateDeepLinkURL(
            url,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorized,
            indexedDomainIdentifier: indexedDomainIdentifier,
            authorizedArticleIDs: authorizedArticleIDs
        ) {
        case .allow(let articleID, let deepLinkURL):
            return .openArticle(articleID: articleID, deepLinkURL: deepLinkURL)
        case .deny(let reason):
            let staleID = CoreSpotlightIndexingPolicy.articleID(fromDeepLinkURL: url)
                .flatMap { CoreSpotlightIndexingPolicy.itemIdentifier(for: $0) }
            return .denied(reason: reason, staleSpotlightIdentifier: staleID)
        }
    }

    /// Builds the set of currently authorized item & article identifiers present in the signed-in user's library.
    public static func authorizedArticleIdentifiers(from items: [LibraryItemViewModel]) -> Set<String> {
        var ids = Set<String>()
        ids.reserveCapacity(items.count * 2)
        for item in items {
            guard item.accessState == .publicFull || item.accessState == .authorizedFull,
                  ImportStatus(rawValue: item.importStatus) == .ready else {
                continue
            }
            if !item.id.isEmpty { ids.insert(item.id) }
            if !item.articleID.isEmpty { ids.insert(item.articleID) }
        }
        return ids
    }

    /// Maps a validated Spotlight `articleID` back to the matching `LibraryItemViewModel.id`
    /// expected by `ReaderPodAppStore.selectedArticleID`.
    public static func resolveLibraryItemID(
        for targetArticleID: String,
        in items: [LibraryItemViewModel]
    ) -> String? {
        if let exact = items.first(where: { $0.id == targetArticleID || $0.articleID == targetArticleID }) {
            return exact.id
        }
        return nil
    }
}
