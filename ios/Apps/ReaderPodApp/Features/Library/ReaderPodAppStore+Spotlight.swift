import Foundation
import ReaderPodCore

/// Phase 2B Core Spotlight lifecycle, privacy settings, and authorized deep-link routing
/// wired cleanly onto `ReaderPodAppStore` without duplicating or replacing GRDB FTS5 search
/// (ADR-0051, Issue #51, Spec 006).
@MainActor
public extension ReaderPodAppStore {
    /// Current signed-in account identifier used strictly to derive an opaque SHA-256 Spotlight domain hash
    /// (raw account ID / email is never persisted to Spotlight).
    var activeSpotlightAccountID: String? {
        guard let raw = spotlightAccountIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    /// Fail-closed authorization gate required for both Spotlight indexing and Spotlight deep-link opening.
    var isAuthorizedForSpotlight: Bool {
        isAuthenticated && hasCompletedOnboarding && activeSpotlightAccountID != nil
    }

    internal var currentSpotlightLease: LiveServicesManager.ProductReadLease? {
        guard isAuthorizedForSpotlight, let lease = spotlightLeaseProvider(),
              lease.subject == activeSpotlightAccountID else { return nil }
        return lease
    }

    private var currentSpotlightItems: [LibraryItemViewModel] {
        guard let lease = currentSpotlightLease, lease == spotlightVerifiedLease else { return [] }
        return spotlightVerifiedItems
    }

    // Only the active-session Library response may supply articles here, never the merged local cache.
    @discardableResult
    internal func acceptSpotlightOwnedItems(
        _ owned: [LibraryItemViewModel], for lease: LiveServicesManager.ProductReadLease
    ) -> Task<Void, Never>? {
        guard currentSpotlightLease == lease else { return nil }
        spotlightVerifiedLease = lease
        spotlightVerifiedItems = owned
        guard isSpotlightIndexingEnabled else { return nil }
        let candidates = owned.map(CoreSpotlightIndexService.makeCandidate(from:))
        let service = spotlightIndexService
        return Task { [weak self] in
            guard self?.currentSpotlightLease == lease else { return }
            _ = await service.indexVerifiedLibrary(candidates, accountID: lease.subject) { [weak self] in
                self?.currentSpotlightLease == lease
            }
        }
    }

    /// Synchronizes observable Settings toggle state from the backing `CoreSpotlightIndexService`.
    /// A user mutation that happens while the service read is in flight must win over the stale read.
    func syncSpotlightPreferencesFromService() async {
        let mutationVersion = spotlightPreferenceMutationVersion
        let settings = await spotlightIndexService.currentSettings()
        guard mutationVersion == spotlightPreferenceMutationVersion else { return }
        isSpotlightIndexingEnabled = settings.isSpotlightIndexingEnabled
        includePrivateSpotlightContent = settings.includePrivateNewslettersAndDocs
    }

    /// Applies opt-in / private-content privacy toggles immediately and updates status copy.
    @discardableResult
    func setSpotlightPrivacySettings(
        enabled: Bool,
        includePrivateContent: Bool
    ) async -> SpotlightExecutionReport {
        spotlightPreferenceMutationVersion &+= 1
        let resolvedIncludePrivate = enabled ? includePrivateContent : false
        isSpotlightIndexingEnabled = enabled
        includePrivateSpotlightContent = resolvedIncludePrivate
        activeSpotlightOperationCount += 1
        isUpdatingSpotlightIndex = true
        defer {
            activeSpotlightOperationCount = max(0, activeSpotlightOperationCount - 1)
            isUpdatingSpotlightIndex = activeSpotlightOperationCount > 0
        }

        let newSettings = SpotlightPrivacySettings(
            isSpotlightIndexingEnabled: enabled,
            includePrivateNewslettersAndDocs: resolvedIncludePrivate
        )
        let lease = currentSpotlightLease
        let accountID = activeSpotlightAccountID
        let candidates = currentSpotlightItems.map(CoreSpotlightIndexService.makeCandidate(from:))
        let report = await spotlightIndexService.updateSettings(
            newSettings, activeAccountID: accountID, isAuthorized: lease != nil, currentCandidates: candidates
        ) { [weak self] in
            guard let self else { return false }
            return self.currentSpotlightLease == lease && self.activeSpotlightAccountID == accountID
        }

        guard currentSpotlightLease == lease, activeSpotlightAccountID == accountID else { return report }
        if !enabled {
            spotlightStatusMessage = report.isAvailable
                ? "Spotlight index cleared."
                : "Spotlight indexing is turned off."
        } else if !report.isAvailable {
            spotlightStatusMessage = "Spotlight indexing is unavailable on this device."
        } else if !isAuthorizedForSpotlight {
            spotlightStatusMessage = "Sign in to index eligible library articles in Spotlight."
        } else if report.indexedItemsCount > 0 {
            spotlightStatusMessage = "Indexed \(report.indexedItemsCount) eligible \(report.indexedItemsCount == 1 ? "item" : "items") for Spotlight."
        } else if report.deletedItemsCount > 0 {
            spotlightStatusMessage = "Removed \(report.deletedItemsCount) private \(report.deletedItemsCount == 1 ? "item" : "items") from Spotlight."
        } else {
            spotlightStatusMessage = "Spotlight indexing is enabled for eligible saved articles."
        }
        return report
    }

    /// Clears all Core Spotlight entries immediately without affecting local GRDB FTS5 search or saved items.
    @discardableResult
    func clearSpotlightIndex() async -> SpotlightExecutionReport {
        activeSpotlightOperationCount += 1
        isUpdatingSpotlightIndex = true
        defer {
            activeSpotlightOperationCount = max(0, activeSpotlightOperationCount - 1)
            isUpdatingSpotlightIndex = activeSpotlightOperationCount > 0
        }

        guard let lease = currentSpotlightLease,
              let domain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: lease.subject) else { return .empty }
        let report = await spotlightIndexService.clearIndexedDomain(domain) { [weak self] in
            self?.currentSpotlightLease == lease
        }
        guard currentSpotlightLease == lease else { return report }
        spotlightStatusMessage = report.isAvailable
            ? "Spotlight index cleared. In-app search is unchanged."
            : "Spotlight indexing is unavailable on this device."
        return report
    }

    /// Flushes any debounced Spotlight upserts (used on background transition & deterministic tests).
    @discardableResult
    func flushSpotlightIndexing() async -> SpotlightExecutionReport {
        await spotlightIndexService.flushPendingWork()
    }

    // MARK: - Lifecycle Sync Hooks (Non-Blocking Off-MainActor)

    internal func scheduleSpotlightUpsert(for item: LibraryItemViewModel) {
        let shouldPurgeIfRestricted = item.accessState != .publicFull && item.accessState != .authorizedFull
        guard isSpotlightIndexingEnabled || shouldPurgeIfRestricted else { return }
        if shouldPurgeIfRestricted {
            scheduleSpotlightDelete(canonicalIDs: [item.id, item.articleID])
            return
        }
        // Ordinary persistence also handles warm-cache rows; it is never an authority to upsert.
        // The next verified Library response publishes the current account's actual metadata.
    }

    internal func scheduleSpotlightDelete(canonicalIDs: [String]) {
        let cleaned = canonicalIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty, let lease = currentSpotlightLease,
              let domain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: lease.subject) else { return }
        let service = spotlightIndexService
        Task { [weak self] in
            await service.deleteVerifiedArticles(cleaned, domain: domain) { [weak self] in
                self?.currentSpotlightLease == lease
            }
        }
    }

    internal func scheduleSpotlightCacheClear() {
        guard let lease = currentSpotlightLease,
              let domain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: lease.subject) else { return }
        let service = spotlightIndexService
        Task { [weak self] in
            _ = await service.clearIndexedDomain(domain) { [weak self] in self?.currentSpotlightLease == lease }
        }
    }

    internal func scheduleSpotlightAccountDeletion(previousAccountID: String?) {
        guard let domain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: previousAccountID) else { return }
        let service = spotlightIndexService
        Task { _ = await service.clearIndexedDomain(domain) }
    }

    internal func scheduleSpotlightEntitlementRevoked(
        affectedCanonicalIDs: [String],
        clearEntireAccountDomain: Bool = false
    ) {
        if clearEntireAccountDomain {
            scheduleSpotlightCacheClear()
        } else {
            scheduleSpotlightDelete(canonicalIDs: affectedCanonicalIDs)
        }
    }

    /// Reconciles index ownership; an unscoped warm Library is not rebuild input.
    @discardableResult
    internal func scheduleSpotlightAccountReconciliation(
        previousAccountID: String?,
        currentAccountID: String?,
        isAuthorized: Bool
    ) -> Task<Void, Never>? {
        let service = spotlightIndexService
        if !isAuthorized || currentSpotlightLease != spotlightVerifiedLease {
            spotlightVerifiedLease = nil
            spotlightVerifiedItems = []
        }

        guard isAuthorized, let currentAccountID else {
            return Task {
                if let priorDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: previousAccountID) {
                    _ = await service.clearIndexedDomain(priorDomain)
                } else if let persistedDomain = await service.currentIndexedDomainIdentifier(),
                          activeSpotlightAccountID == nil {
                    _ = await service.clearIndexedDomain(persistedDomain) { [weak self] in
                        self?.activeSpotlightAccountID == nil
                    }
                }
            }
        }

        if let previousAccountID, previousAccountID != currentAccountID {
            return Task {
                if let previousDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: previousAccountID) {
                    _ = await service.clearIndexedDomain(previousDomain) { [weak self] in
                        self?.activeSpotlightAccountID != previousAccountID
                    }
                }
            }
        }

        guard previousAccountID == nil else { return nil }
        return Task {
            let persistedDomain = await service.currentIndexedDomainIdentifier()
            let expectedDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: currentAccountID)
            if let persistedDomain, persistedDomain != expectedDomain {
                _ = await service.clearIndexedDomain(persistedDomain) { [weak self] in
                    self?.activeSpotlightAccountID == currentAccountID
                }
            }
            // Keep an existing matching index, but never build from a scope-less startup cache.
        }
    }

    // MARK: - Authorized Spotlight & Deep-Link Navigation Routing

    /// Routes a Spotlight `CSSearchableItemActivityIdentifier` (`article:<id>`) strictly into existing
    /// SwiftUI article navigation after verifying account authorization and local library membership.
    @discardableResult
    func handleSpotlightIdentifier(_ identifier: String) async -> SpotlightDeepLinkResolution {
        let lease = currentSpotlightLease
        let indexedDomain = await spotlightIndexService.currentIndexedDomainIdentifier()
        let policy = await spotlightIndexService.currentPolicy()
        guard lease == currentSpotlightLease else {
            return .denied(reason: .articleNotAuthorizedOrMissing, staleSpotlightIdentifier: nil)
        }
        // An OS result arriving after removal is not proof of current Library ownership.
        if isAuthorizedForSpotlight, indexedDomain == nil {
            return await applySpotlightOpenDecision(
                .deny(.articleNotAuthorizedOrMissing), fallbackStaleIdentifier: nil
            )
        }
        let scoped = SpotlightSystemItemKey.decode(identifier)
        if isAuthorizedForSpotlight {
            guard let scoped,
                  scoped.domain == CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: activeSpotlightAccountID) else {
                return .denied(reason: .accountMismatch, staleSpotlightIdentifier: nil)
            }
        }
        let authorizedIDs = SpotlightActivityRouter.authorizedArticleIdentifiers(from: currentSpotlightItems)
        let decision = policy.evaluateOpenRequest(
            identifier: scoped?.articleIdentifier ?? identifier,
            currentAccountID: activeSpotlightAccountID,
            isAuthorized: isAuthorizedForSpotlight,
            indexedDomainIdentifier: indexedDomain,
            authorizedArticleIDs: authorizedIDs
        )
        // Only an exact scoped browser result may trigger physical cleanup.
        return await applySpotlightOpenDecision(decision, fallbackStaleIdentifier: scoped == nil ? nil : identifier)
    }

    /// Routes an incoming `readerpod://article/<id>` URL using the exact same fail-closed authorization gate.
    @discardableResult
    func handleSpotlightDeepLinkURL(_ url: URL) async -> SpotlightDeepLinkResolution {
        let lease = currentSpotlightLease
        let indexedDomain = await spotlightIndexService.currentIndexedDomainIdentifier()
        let policy = await spotlightIndexService.currentPolicy()
        guard lease == currentSpotlightLease else {
            return .denied(reason: .articleNotAuthorizedOrMissing, staleSpotlightIdentifier: nil)
        }
        let authorizedIDs = SpotlightActivityRouter.authorizedArticleIdentifiers(from: currentSpotlightItems)

        let resolution = SpotlightActivityRouter.resolveNavigationTarget(
            from: url,
            currentAccountID: activeSpotlightAccountID,
            isAuthorized: isAuthorizedForSpotlight,
            indexedDomainIdentifier: indexedDomain,
            authorizedArticleIDs: authorizedIDs,
            policy: policy
        )
        switch resolution {
        case .openArticle(let articleID, let deepLinkURL):
            return await applySpotlightOpenDecision(
                .allow(articleID: articleID, deepLinkURL: deepLinkURL),
                fallbackStaleIdentifier: nil
            )
        case .denied(let reason, let staleID):
            // A URL has no Spotlight provenance; it must not remove an index entry.
            _ = await applySpotlightOpenDecision(.deny(reason), fallbackStaleIdentifier: nil)
            return .denied(reason: reason, staleSpotlightIdentifier: staleID)
        case .notHandled:
            return .notHandled
        }
    }

    private func applySpotlightOpenDecision(
        _ decision: SpotlightOpenDecision,
        fallbackStaleIdentifier: String?
    ) async -> SpotlightDeepLinkResolution {
        switch decision {
        case .allow(let articleID, let deepLinkURL):
            let owned = currentSpotlightItems
            guard let matchedItemID = SpotlightActivityRouter.resolveLibraryItemID(for: articleID, in: owned),
                  let confirmed = owned.first(where: { $0.id == matchedItemID }),
                  items.contains(where: { $0.id == matchedItemID && $0.articleID == confirmed.articleID }) else {
                if let stale = fallbackStaleIdentifier {
                    await spotlightIndexService.pruneStaleSpotlightItem(identifier: stale)
                }
                bannerMessage = "This article is no longer available in your library."
                return .denied(
                    reason: .articleNotAuthorizedOrMissing,
                    staleSpotlightIdentifier: fallbackStaleIdentifier
                )
            }
            selectedPrimaryTab = .queue
            selectedSidebarDestination = .primary(.queue)
            selectedArticleID = matchedItemID
            return .openArticle(articleID: matchedItemID, deepLinkURL: deepLinkURL)

        case .deny(let reason):
            if let stale = fallbackStaleIdentifier,
               reason == .accountMismatch || reason == .articleNotAuthorizedOrMissing {
                await spotlightIndexService.pruneStaleSpotlightItem(identifier: stale)
            }
            switch reason {
            case .unauthenticated, .missingAccountIdentity:
                bannerMessage = "Sign in to open saved articles from Spotlight."
            case .accountMismatch:
                bannerMessage = "This Spotlight result belongs to a different account."
            case .articleNotAuthorizedOrMissing:
                bannerMessage = "This article is no longer available in your library."
            case .invalidIdentifier:
                bannerMessage = "Unsupported ReaderPod link."
            }
            return .denied(reason: reason, staleSpotlightIdentifier: fallbackStaleIdentifier)
        }
    }
}
