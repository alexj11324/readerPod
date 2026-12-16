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
        guard isAuthenticated, hasCompletedOnboarding,
              let owner = ReadingProjection.ownerKey(activeSpotlightAccountID) else { return false }
        return localLibraryScope == .account(owner)
    }

    private var spotlightLibraryItems: [LibraryItemViewModel] {
        guard isAuthorizedForSpotlight, let owner = localLibraryScope?.owner else { return [] }
        return items.filter { $0.readOwnerKey == owner }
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
        let candidates = spotlightLibraryItems.map(CoreSpotlightIndexService.makeCandidate(from:))
        let report = await spotlightIndexService.updateSettings(
            newSettings,
            activeAccountID: activeSpotlightAccountID,
            isAuthorized: isAuthorizedForSpotlight,
            currentCandidates: candidates
        )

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

        let report = await spotlightIndexService.handleCacheCleared(
            activeAccountID: activeSpotlightAccountID,
            isAuthorized: isAuthorizedForSpotlight,
            rebuildCandidates: []
        )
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
        guard isSpotlightIndexingEnabled || shouldPurgeIfRestricted,
              isAuthorizedForSpotlight, isVisibleLibraryItem(item) else { return }
        let accountID = activeSpotlightAccountID
        let epoch = readingEpoch
        let service = spotlightIndexService
        Task { @MainActor [weak self] in
            guard let self, self.isAuthorizedForSpotlight, self.activeSpotlightAccountID == accountID,
                  self.readingEpoch == epoch, self.isVisibleLibraryItem(item),
                  self.items.contains(where: { $0.id == item.id && $0 == item }) else { return }
            await service.enqueueArticleUpsert(
                CoreSpotlightIndexService.makeCandidate(from: item),
                accountID: accountID,
                isAuthorized: true
            )
        }
    }

    internal func scheduleSpotlightDelete(canonicalIDs: [String]) {
        let cleaned = canonicalIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        let service = spotlightIndexService
        Task {
            _ = await service.deleteArticles(canonicalIDs: cleaned)
        }
    }

    internal func scheduleSpotlightCacheClear() {
        let accountID = activeSpotlightAccountID
        let authorized = isAuthorizedForSpotlight
        let service = spotlightIndexService
        Task {
            _ = await service.handleCacheCleared(
                activeAccountID: accountID,
                isAuthorized: authorized,
                rebuildCandidates: []
            )
        }
    }

    internal func scheduleSpotlightAccountDeletion(previousAccountID: String?) {
        lastReconciledSpotlightAccountID = nil
        spotlightPreferenceMutationVersion &+= 1
        isSpotlightIndexingEnabled = false
        includePrivateSpotlightContent = false
        spotlightStatusMessage = nil
        let service = spotlightIndexService
        Task {
            _ = await service.updateSettings(
                SpotlightPrivacySettings(
                    isSpotlightIndexingEnabled: false,
                    includePrivateNewslettersAndDocs: false
                ),
                activeAccountID: nil,
                isAuthorized: false,
                currentCandidates: []
            )
            _ = await service.handleAccountDeletion(previousAccountID: previousAccountID)
        }
    }

    internal func scheduleSpotlightEntitlementRevoked(
        affectedCanonicalIDs: [String],
        clearEntireAccountDomain: Bool = false
    ) {
        let accountID = activeSpotlightAccountID
        let service = spotlightIndexService
        Task {
            _ = await service.handleEntitlementRevoked(
                affectedCanonicalIDs: affectedCanonicalIDs,
                clearEntireAccountDomain: clearEntireAccountDomain,
                accountID: accountID
            )
        }
    }

    /// Reconciles Spotlight state on auth transitions, including cold-start cross-account residue detection.
    internal func scheduleSpotlightAccountReconciliation(
        previousAccountID: String?,
        currentAccountID: String?,
        isAuthorized: Bool
    ) {
        let service = spotlightIndexService
        let candidates = spotlightLibraryItems.map(CoreSpotlightIndexService.makeCandidate(from:))
        let epoch = readingEpoch

        // Signed out or deauthorized -> immediate wipe
        if !isAuthorized || currentAccountID == nil {
            guard previousAccountID != nil else {
                // Even on cold start while signed out, scrub any stale persisted domain residue.
                Task {
                    if await service.currentIndexedDomainIdentifier() != nil {
                        _ = await service.handleSignOut(previousAccountID: nil)
                    }
                }
                return
            }
            Task {
                _ = await service.handleSignOut(previousAccountID: previousAccountID)
            }
            return
        }

        // Account switched A -> B in-session -> immediate wipe of A + bounded re-index of B if opted in
        if let previousAccountID, previousAccountID != currentAccountID {
            Task { @MainActor [weak self] in
                guard let self, self.isAuthorizedForSpotlight, self.activeSpotlightAccountID == currentAccountID,
                      self.readingEpoch == epoch else { return }
                _ = await service.handleAccountSwitch(
                    previousAccountID: previousAccountID,
                    newAccountID: currentAccountID,
                    isAuthorized: true,
                    newCandidates: candidates
                )
            }
            return
        }

        // Initial active reconciliation -> verify persisted domain matches current account (guards cold-start switch)
        if previousAccountID == nil {
            Task { @MainActor [weak self] in
                let persistedDomain = await service.currentIndexedDomainIdentifier()
                guard let self, self.isAuthorizedForSpotlight, self.activeSpotlightAccountID == currentAccountID,
                      self.readingEpoch == epoch else { return }
                let expectedDomain = CoreSpotlightIndexingPolicy.domainIdentifier(forAccountID: currentAccountID)
                if let persistedDomain, persistedDomain != expectedDomain {
                    _ = await service.handleAccountSwitch(
                        previousAccountID: nil,
                        newAccountID: currentAccountID,
                        isAuthorized: true,
                        newCandidates: candidates
                    )
                } else if await service.currentSettings().isSpotlightIndexingEnabled, !candidates.isEmpty,
                          self.isAuthorizedForSpotlight, self.activeSpotlightAccountID == currentAccountID,
                          self.readingEpoch == epoch {
                    _ = await service.reindexLibrary(
                        candidates: candidates,
                        accountID: currentAccountID,
                        isAuthorized: true
                    )
                }
            }
        }
    }

    // MARK: - Authorized Spotlight & Deep-Link Navigation Routing

    /// Routes a Spotlight `CSSearchableItemActivityIdentifier` (`article:<id>`) strictly into existing
    /// SwiftUI article navigation after verifying account authorization and local library membership.
    @discardableResult
    func handleSpotlightIdentifier(_ identifier: String) async -> SpotlightDeepLinkResolution {
        let indexedDomain = await spotlightIndexService.currentIndexedDomainIdentifier()
        let policy = await spotlightIndexService.currentPolicy()
        let authorizedIDs = SpotlightActivityRouter.authorizedArticleIdentifiers(from: spotlightLibraryItems)

        let decision = policy.evaluateOpenRequest(
            identifier: identifier,
            currentAccountID: activeSpotlightAccountID,
            isAuthorized: isAuthorizedForSpotlight,
            indexedDomainIdentifier: indexedDomain,
            authorizedArticleIDs: authorizedIDs
        )
        return await applySpotlightOpenDecision(decision, fallbackStaleIdentifier: identifier)
    }

    /// Routes an incoming `readerpod://article/<id>` URL using the exact same fail-closed authorization gate.
    @discardableResult
    func handleSpotlightDeepLinkURL(_ url: URL) async -> SpotlightDeepLinkResolution {
        let indexedDomain = await spotlightIndexService.currentIndexedDomainIdentifier()
        let policy = await spotlightIndexService.currentPolicy()
        let authorizedIDs = SpotlightActivityRouter.authorizedArticleIdentifiers(from: spotlightLibraryItems)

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
                fallbackStaleIdentifier: CoreSpotlightIndexingPolicy.itemIdentifier(for: articleID)
            )
        case .denied(let reason, let staleID):
            return await applySpotlightOpenDecision(.deny(reason), fallbackStaleIdentifier: staleID)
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
            guard let matchedItemID = SpotlightActivityRouter.resolveLibraryItemID(for: articleID, in: spotlightLibraryItems) else {
                if let stale = fallbackStaleIdentifier ?? CoreSpotlightIndexingPolicy.itemIdentifier(for: articleID) {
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
