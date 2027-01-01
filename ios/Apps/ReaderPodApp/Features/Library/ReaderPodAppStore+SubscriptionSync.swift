import Foundation
import os
import ReaderPodCore

/// Encapsulates fail-closed session admission for Spec 011 pure cloud-sync feed operations.
/// In production this wraps `LiveServicesManager.requireProductAdmission()` and re-verifies
/// `LiveServicesManager.hasProductAdmission(lease)` + matching `currentUserID` before commit.
internal struct CloudFeedSessionAdmission: Sendable {
    let userID: String
    let isStillAdmitted: @MainActor () -> Bool
}

/// Structured outcome returned by `ReaderPodAppStore.syncFeedsFromCloudDetailed(trigger:)` so
/// UI surfaces distinguish genuine "Up to date" from offline, unauthenticated, or server errors.
public struct CloudFeedSyncResult: Equatable, Sendable {
    public let newItemsCount: Int
    public let subscriptionsSucceeded: Bool
    public let inboxSucceeded: Bool
    public let isOffline: Bool
    public let isUnauthenticated: Bool
    public let didSkipBecauseBusy: Bool

    public var succeeded: Bool {
        subscriptionsSucceeded && inboxSucceeded
    }

    public var failed: Bool {
        !succeeded && !isOffline && !didSkipBecauseBusy
    }

    public init(
        newItemsCount: Int = 0,
        subscriptionsSucceeded: Bool = false,
        inboxSucceeded: Bool = false,
        isOffline: Bool = false,
        isUnauthenticated: Bool = false,
        didSkipBecauseBusy: Bool = false
    ) {
        self.newItemsCount = newItemsCount
        self.subscriptionsSucceeded = subscriptionsSucceeded
        self.inboxSucceeded = inboxSucceeded
        self.isOffline = isOffline
        self.isUnauthenticated = isUnauthenticated
        self.didSkipBecauseBusy = didSkipBecauseBusy
    }
}

private let subscriptionSyncLogger = Logger(
    subsystem: "app.readerpod.ios",
    category: "SubscriptionSync"
)

private enum SubscriptionCloudSyncTransport {
    static let httpClient = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(
            defaultTimeout: 20,
            maxRetries: 2
        ),
        transport: ReaderPodURLSessions.api,
        streamingSession: ReaderPodURLSessions.api
    )

    static func versionedAPIBaseURL() -> URL {
        let base = LiveServicesManager.apiBaseURL
        let trimmedPath = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath == "v1" || trimmedPath.hasSuffix("/v1") {
            return base
        }
        return base.appendingPathComponent("v1")
    }

    static func makeAPIClient(interactive: Bool = false) -> ReaderPodAPIClient {
        ReaderPodAPIClient(
            baseURL: versionedAPIBaseURL(),
            tokenProvider: ClerkAuthTokenProvider(),
            transport: interactive ? ResilientHTTPClient.interactive : httpClient,
            requireAuthToken: true
        )
    }
}

@MainActor
private final class SubscriptionCloudSyncTracker {
    static let shared = SubscriptionCloudSyncTracker()

    final class Entry {
        weak var store: ReaderPodAppStore?
        var isHydrating: Bool = false
        var lastHydratedUserID: String?
        var lastHydratedAt: Date?
        var lastKnownSubscriptionCount: Int = 0
        var mutationEpoch: UInt64 = 0
        var pendingUnfollowCounts: [String: Int] = [:]
        var unfollowedEpochByFeedKey: [String: UInt64] = [:]
        var unfollowedEpochByID: [String: UInt64] = [:]

        init(store: ReaderPodAppStore) {
            self.store = store
        }

        func pruneStaleUnfollowEpochsIfNeeded() {
            guard unfollowedEpochByFeedKey.count > 128 || unfollowedEpochByID.count > 128 else {
                return
            }
            let cutoff = mutationEpoch > 64 ? mutationEpoch - 64 : 0
            unfollowedEpochByFeedKey = unfollowedEpochByFeedKey.filter { $0.value >= cutoff }
            unfollowedEpochByID = unfollowedEpochByID.filter { $0.value >= cutoff }
        }
    }

    private var entries: [Entry] = []

    func entry(for store: ReaderPodAppStore) -> Entry {
        entries.removeAll { $0.store == nil }
        if let existing = entries.first(where: { $0.store === store }) {
            return existing
        }
        let created = Entry(store: store)
        entries.append(created)
        return created
    }
}

/// Cloud synchronization for RSS/Atom feed subscriptions (`GET /v1/feeds/subscriptions`,
/// `DELETE /v1/feeds/subscriptions/{id}`, and undo re-follow via `POST /v1/feeds/subscriptions`).
@MainActor
public extension ReaderPodAppStore {
    private static let cloudSubscriptionHydrationCooldownSeconds: TimeInterval = 60

    /// Synchronizes a local feed unfollow to the backend (`DELETE /v1/feeds/subscriptions/{id}`)
    /// using `ResilientHTTPClient`. If the local subscription ID is not a server UUID or returns
    /// HTTP 404/422 (e.g. created locally prior to cloud ID reconciliation), resolves the server
    /// subscription ID via `GET /v1/feeds/subscriptions` matching normalized `feedURL` and deletes it.
    func syncUnfollowFeedToCloud(subscriptionID: String, feedURL: String) async {
        let trimmedID = subscriptionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFeedKey = AuthorIdentityMatcher.normalizedFeedURL(feedURL)

        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        tracker.mutationEpoch &+= 1
        let unfollowEpoch = tracker.mutationEpoch
        if !normalizedFeedKey.isEmpty {
            tracker.pendingUnfollowCounts[normalizedFeedKey, default: 0] += 1
            tracker.unfollowedEpochByFeedKey[normalizedFeedKey] = unfollowEpoch
        }
        if !trimmedID.isEmpty {
            tracker.unfollowedEpochByID[trimmedID.lowercased()] = unfollowEpoch
        }
        tracker.pruneStaleUnfollowEpochsIfNeeded()
        defer {
            if !normalizedFeedKey.isEmpty {
                let remaining = (tracker.pendingUnfollowCounts[normalizedFeedKey] ?? 1) - 1
                if remaining <= 0 {
                    tracker.pendingUnfollowCounts.removeValue(forKey: normalizedFeedKey)
                } else {
                    tracker.pendingUnfollowCounts[normalizedFeedKey] = remaining
                }
            }
            tracker.lastKnownSubscriptionCount = subscriptions.count
        }

        guard isAuthenticated, LiveServicesManager.isSignedIn, !isOfflineMode else {
            return
        }
        guard !trimmedID.isEmpty || !normalizedFeedKey.isEmpty else {
            return
        }

        let startingUserID = LiveServicesManager.currentUserID
        let client = SubscriptionCloudSyncTransport.makeAPIClient()
        var needsRemoteLookupByFeedURL = false

        if UUID(uuidString: trimmedID) != nil {
            do {
                try await client.unsubscribeFeed(subscriptionID: trimmedID)
                subscriptionSyncLogger.debug(
                    "Synced RSS unfollow to cloud for subscription \(trimmedID, privacy: .public)"
                )
                return
            } catch is CancellationError {
                return
            } catch let apiError as ReaderPodAPIError {
                if Self.isAuthenticationAPIError(apiError) {
                    subscriptionSyncLogger.warning(
                        "Skipping cloud RSS unfollow due to missing or expired authentication"
                    )
                    return
                }
                if Self.shouldResolveRemoteSubscriptionID(after: apiError) {
                    needsRemoteLookupByFeedURL = true
                } else {
                    subscriptionSyncLogger.warning(
                        "Cloud RSS unfollow failed for \(trimmedID, privacy: .public): \(String(describing: apiError), privacy: .public)"
                    )
                    return
                }
            } catch {
                subscriptionSyncLogger.warning(
                    "Cloud RSS unfollow failed for \(trimmedID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                return
            }
        } else {
            needsRemoteLookupByFeedURL = true
        }

        guard needsRemoteLookupByFeedURL, !normalizedFeedKey.isEmpty else {
            return
        }
        guard isAuthenticated, LiveServicesManager.currentUserID == startingUserID else {
            return
        }

        do {
            let remoteSubscriptions = try await client.listFeedSubscriptions()
            let matchingRemoteIDs = remoteSubscriptions
                .filter { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedFeedKey }
                .map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { candidate in
                    !candidate.isEmpty
                        && candidate.caseInsensitiveCompare(trimmedID) != .orderedSame
                        && UUID(uuidString: candidate) != nil
                }

            for remoteID in matchingRemoteIDs {
                guard isAuthenticated, LiveServicesManager.currentUserID == startingUserID else {
                    return
                }
                do {
                    try await client.unsubscribeFeed(subscriptionID: remoteID)
                    subscriptionSyncLogger.debug(
                        "Synced RSS unfollow to cloud via feed URL resolution (\(remoteID, privacy: .public))"
                    )
                } catch let apiError as ReaderPodAPIError
                    where Self.httpStatusCode(from: apiError) == 404 {
                    subscriptionSyncLogger.debug(
                        "Cloud RSS subscription \(remoteID, privacy: .public) was already deleted"
                    )
                }
            }
        } catch is CancellationError {
            return
        } catch {
            subscriptionSyncLogger.warning(
                "Failed to resolve remote RSS subscription for unfollow: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Re-subscribes a restored feed on the backend (`POST /v1/feeds/subscriptions`) after Undo
    /// without mutating local subscription status if the device is offline or the call fails.
    func syncFollowFeedToCloud(feedURL: String) async {
        let trimmedURL = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFeedKey = AuthorIdentityMatcher.normalizedFeedURL(trimmedURL)
        guard !trimmedURL.isEmpty, !normalizedFeedKey.isEmpty else {
            return
        }

        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        tracker.mutationEpoch &+= 1
        tracker.unfollowedEpochByFeedKey.removeValue(forKey: normalizedFeedKey)
        for existing in subscriptions
            where AuthorIdentityMatcher.normalizedFeedURL(existing.feedURL) == normalizedFeedKey {
            tracker.unfollowedEpochByID.removeValue(
                forKey: existing.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }

        guard isAuthenticated, LiveServicesManager.isSignedIn, !isOfflineMode else {
            return
        }
        guard subscriptions.contains(where: {
            AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedFeedKey
        }) else {
            return
        }

        let startingUserID = LiveServicesManager.currentUserID
        let client = SubscriptionCloudSyncTransport.makeAPIClient()
        do {
            _ = try await client.subscribeFeed(feedURL: trimmedURL)
            guard isAuthenticated, LiveServicesManager.currentUserID == startingUserID else {
                return
            }
            tracker.lastKnownSubscriptionCount = subscriptions.count
        } catch is CancellationError {
            return
        } catch {
            subscriptionSyncLogger.warning(
                "Failed to re-sync undone RSS unfollow to cloud: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Hydrates cloud RSS/Atom feed subscriptions (`GET /v1/feeds/subscriptions`) when signed in
    /// and merges missing remote subscriptions into `subscriptions` without duplicating existing items.
    func hydrateCloudFeedSubscriptionsIfNeeded() async {
        await hydrateCloudFeedSubscriptions(force: false)
    }

    /// Hydrates cloud RSS/Atom feed subscriptions, optionally bypassing the short freshness cooldown
    /// (for explicit pull-to-refresh).
    func hydrateCloudFeedSubscriptions(force: Bool) async {
        _ = await hydrateCloudFeedSubscriptionsWithResult(force: force)
    }

    @discardableResult
    internal func hydrateCloudFeedSubscriptionsWithResult(force: Bool) async -> Bool {
        guard !isOfflineMode else {
            return false
        }
        guard let admission = await resolveCloudFeedSessionAdmission() else {
            return false
        }

        let currentUserID = admission.userID
        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        guard !tracker.isHydrating else {
            return false
        }

        let localStoreWasWiped = subscriptions.isEmpty && tracker.lastKnownSubscriptionCount > 0
        if !force,
           !localStoreWasWiped,
           tracker.lastHydratedUserID == currentUserID,
           let lastHydratedAt = tracker.lastHydratedAt,
           Date().timeIntervalSince(lastHydratedAt) < Self.cloudSubscriptionHydrationCooldownSeconds {
            return true
        }

        let fetchEpoch = tracker.mutationEpoch
        tracker.isHydrating = true
        defer { tracker.isHydrating = false }

        guard let client = resolvedCloudFeedAPIClient(interactive: force) else {
            return false
        }
        let remoteSubscriptions: [FeedSubscriptionDTO]
        do {
            remoteSubscriptions = try await client.listFeedSubscriptions()
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return false
            }
            subscriptionSyncLogger.warning(
                "Failed to hydrate cloud RSS subscriptions: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }

        // Fail-closed: verify user did not sign out or switch accounts while the request was in flight.
        guard !Task.isCancelled, admission.isStillAdmitted() else {
            return false
        }

        let addedCount = mergeCloudFeedSubscriptions(remoteSubscriptions, fetchedAtEpoch: fetchEpoch)
        tracker.lastHydratedUserID = currentUserID
        tracker.lastHydratedAt = Date()
        tracker.lastKnownSubscriptionCount = subscriptions.count
        if addedCount > 0 {
            subscriptionSyncLogger.debug(
                "Hydrated \(addedCount, privacy: .public) cloud RSS subscriptions"
            )
        }
        return true
    }

    /// Spec 011 (T015 / FR-009): Pure cloud-sync Feeds pull-to-refresh.
    /// Executes `GET /v1/feeds/subscriptions` and cloud inbox sync (`GET /v1/sync/pull` +
    /// `GET /v1/library/items?state=inbox`) concurrently with fail-closed session & offline guards,
    /// making **0** calls to `refreshAllRSSFeeds()` or `POST /v1/feeds/fetch`.
    @discardableResult
    func syncFeedsFromCloud(trigger: String = "pull_to_refresh") async -> Int {
        await syncFeedsFromCloudDetailed(trigger: trigger).newItemsCount
    }

    /// Detailed variant returning explicit success/failure/offline state so UI surfaces never mask
    /// failed syncs as "Up to date" and never advance `lastFeedsCloudSyncedAt` on partial/inbox failure.
    func syncFeedsFromCloudDetailed(trigger: String = "pull_to_refresh") async -> CloudFeedSyncResult {
        guard !isOfflineMode else {
            return CloudFeedSyncResult(isOffline: true)
        }
        guard !isRefreshingFeeds else {
            return CloudFeedSyncResult(didSkipBecauseBusy: true)
        }
        guard let admission = await resolveCloudFeedSessionAdmission() else {
            return CloudFeedSyncResult(isUnauthenticated: true)
        }
        guard let client = resolvedCloudFeedAPIClient(interactive: true) else {
            return CloudFeedSyncResult(isUnauthenticated: true)
        }

        guard !cloudInboxDrainInFlight else {
            return CloudFeedSyncResult(didSkipBecauseBusy: true)
        }
        cloudInboxDrainInFlight = true
        isRefreshingFeeds = true
        defer {
            isRefreshingFeeds = false
            finishCloudInboxDrain()
        }

        let timer = ReliabilityOperationTimer()
        let activeSubCount = subscriptions.filter { $0.status != .paused }.count

        async let subsSuccessTask: Bool = hydrateCloudFeedSubscriptionsWithResult(force: true)
        async let inboxResultTask: Result<CloudInboxFetchOutcome, Error> = fetchCloudInboxItems(
            using: client,
            admission: admission
        )

        let subsSucceeded = await subsSuccessTask
        let inboxResult = await inboxResultTask

        // Fail-closed: verify user did not sign out or switch accounts while in flight.
        guard !Task.isCancelled, !isOfflineMode, admission.isStillAdmitted() else {
            return CloudFeedSyncResult(
                isOffline: isOfflineMode,
                isUnauthenticated: !isOfflineMode
            )
        }

        var newlyAddedCount = 0
        var inboxSucceeded = false
        var errorCategory: ReliabilityErrorCategory = .none

        switch inboxResult {
        case .success(let outcome):
            inboxSucceeded = true
            newlyAddedCount = mergeCloudInboxItems(outcome.items)
            if let cursorToSave = outcome.cursorToPersist {
                try? cloudFeedDatabase?.saveSyncCursor(cursorToSave)
            }
        case .failure(let error):
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return CloudFeedSyncResult()
            }
            errorCategory = ReliabilityErrorCategory.fromFeedCategory(
                FeedRefreshErrorCategory.classify(error, isDeviceOffline: isOfflineMode)
            )
            subscriptionSyncLogger.warning(
                "Cloud inbox sync failed: \(error.localizedDescription, privacy: .public)"
            )
        }

        // Only advance `lastFeedsCloudSyncedAt` when BOTH subscription health and cloud inbox sync succeeded;
        // never claim "Last synced just now" if inbox fetch failed.
        if subsSucceeded && inboxSucceeded {
            lastFeedsCloudSyncedAt = Date()
        }

        let resultState: ReliabilityResult = {
            if subsSucceeded && inboxSucceeded { return .success }
            if subsSucceeded || inboxSucceeded { return .partial }
            return .failure
        }()
        LiveServicesManager.reliabilityTelemetry.recordFeedRefreshCompleted(
            operationID: timer.operationID,
            sourceType: .rss,
            result: resultState,
            errorCategory: errorCategory,
            durationMS: timer.elapsedMilliseconds(),
            feedCount: max(activeSubCount, subscriptions.count),
            failedCount: (subsSucceeded && inboxSucceeded) ? 0 : 1,
            itemsAdded: newlyAddedCount,
            cacheHit: .network,
            networkState: ReliabilityNetworkState(isOffline: isOfflineMode),
            parserPath: "cloud_sync",
            syncMode: "cloud_sync",
            trigger: trigger
        )
        return CloudFeedSyncResult(
            newItemsCount: newlyAddedCount,
            subscriptionsSucceeded: subsSucceeded,
            inboxSucceeded: inboxSucceeded
        )
    }

    /// Fetches authoritative articles attributed to a followed subscription via server-side
    /// `FeedSourceArticle` foreign-key links (`GET /v1/feeds/subscriptions/{subscription_id}/articles`).
    func fetchCloudFeedSubscriptionArticles(
        subscriptionID: String,
        limit: Int = 50
    ) async throws -> FeedSubscriptionArticlesResponseDTO {
        guard !isOfflineMode else {
            throw URLError(.notConnectedToInternet)
        }
        guard let admission = await resolveCloudFeedSessionAdmission() else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let client = resolvedCloudFeedAPIClient(interactive: true) else {
            throw URLError(.userAuthenticationRequired)
        }
        let response = try await client.fetchFeedSubscriptionArticles(
            subscriptionID: subscriptionID,
            limit: limit
        )
        guard !Task.isCancelled, admission.isStillAdmitted() else {
            throw CancellationError()
        }
        return response
    }

    /// Triggers optional Phase 4 Pro single-source manual feed refresh with server-enforced
    /// 15-minute cooldown (`POST /v1/feeds/subscriptions/{subscription_id}/refresh`).
    func triggerManualFeedRefresh(
        subscriptionID: String
    ) async throws -> ManualFeedRefreshOutcome {
        guard !isOfflineMode else {
            throw URLError(.notConnectedToInternet)
        }
        guard let admission = await resolveCloudFeedSessionAdmission() else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let client = resolvedCloudFeedAPIClient(interactive: true) else {
            throw URLError(.userAuthenticationRequired)
        }
        let outcome = try await client.triggerManualFeedRefresh(subscriptionID: subscriptionID)
        guard !Task.isCancelled, admission.isStillAdmitted() else {
            throw CancellationError()
        }
        return outcome
    }

    /// Reconciles cloud `LibraryItemDTO` inbox rows against local `items` using deterministic
    /// `CloudLocalInboxDeduplicator` (`serverID`, `articleID`, `CanonicalURLNormalizer.normalizedKey`),
    /// producing **0 duplicates** while preserving reading progress, curated state, tags, notes, and GRDB state.
    @discardableResult
    internal func mergeCloudInboxItems(_ remoteDTOs: [LibraryItemDTO]) -> Int {
        guard !remoteDTOs.isEmpty else { return 0 }

        let filteredDTOs = remoteDTOs.filter { dto in
            dto.savedVia != .fileImport && dto.article.sourceType != .pdf && dto.article.sourceType != .epub
        }
        guard !filteredDTOs.isEmpty else { return 0 }

        let localSnapshots: [CloudLocalInboxItemSnapshot] = items.map { item in
            CloudLocalInboxItemSnapshot(
                id: item.id,
                articleID: item.articleID,
                canonicalURL: item.canonicalURL,
                state: item.state,
                progressRatio: item.progressRatio,
                progressLocatorID: item.progressLocatorID,
                isFavorite: item.isFavorite,
                isPinned: item.isPinned,
                tags: item.tags,
                note: item.note,
                queueOrder: item.queueOrder,
                savedAt: item.savedAt,
                isProtectedPrivateOrAuthorized: Self.isProtectedPrivateOrAuthorizedItem(item)
            )
        }

        let plan = CloudLocalInboxDeduplicator.reconcile(
            localItems: localSnapshots,
            cloudItems: filteredDTOs
        )

        var merged = items
        var recordsToPersist: [LibraryItemViewModel] = []
        var localIDsToDeleteFromDB: [String] = []
        var didMutate = false
        var addedCount = 0

        for update in plan.matchedUpdates {
            let existing = merged[update.localIndex]
            let dto = filteredDTOs[update.cloudIndex]
            // A metadata inbox refresh is not an edition publication. In
            // particular, do not stamp old accepted blocks with the newer
            // server version while an approved correction is deferred.
            let preserveStoredEdition = existing.id == dto.id &&
                existing.articleID == dto.articleID &&
                existing.sourceType == .web && existing.accessState == .publicFull &&
                dto.article.sourceType == .web && dto.article.accessState == .publicFull &&
                !Self.isProtectedPrivateOrAuthorizedItem(existing) &&
                dto.savedVia != .authorizedWeb && dto.savedVia != .fileImport &&
                dto.savedVia != .newsletterForwarding &&
                existing.contentVersion != dto.article.contentVersion &&
                Self.hasSubstantialExtractedBody(existing)
            var updated = preserveStoredEdition ? existing : makeViewModel(
                from: dto,
                blocks: existing.blocks,
                fallbackSummary: existing.summary
            )
            if Self.isPoisonedGmailLoginItem(updated) {
                continue
            }
            if updated.authors.isEmpty && !existing.authors.isEmpty {
                updated.authors = existing.authors
            }
            if updated.estimatedMinutes == 0 && existing.estimatedMinutes > 0 {
                updated.estimatedMinutes = existing.estimatedMinutes
            }
            if updated.blocks.isEmpty && !existing.blocks.isEmpty {
                updated.blocks = existing.blocks
            }
            if !existing.transcriptSegments.isEmpty && updated.transcriptSegments.isEmpty {
                updated.transcriptSegments = existing.transcriptSegments
                updated.transcriptMetadata = existing.transcriptMetadata
            }
            if existing.bodyCompleteness == .full && !existing.blocks.isEmpty && updated.bodyCompleteness != .full {
                updated.bodyCompleteness = .full
            }
            updated.state = update.preservedUserState.state
            updated.progressRatio = update.preservedUserState.progressRatio
            updated.progressLocatorID = update.preservedUserState.progressLocatorID
            updated.isFavorite = update.preservedUserState.isFavorite
            updated.isPinned = update.preservedUserState.isPinned
            updated.tags = update.preservedUserState.tags
            updated.note = update.preservedUserState.note
            updated.queueOrder = update.preservedUserState.queueOrder
            updated.savedAt = update.preservedUserState.savedAt

            if existing.id != updated.id {
                localIDsToDeleteFromDB.append(existing.id)
                unmarkProvisionalLocalItem(existing.id)
            }
            unmarkProvisionalLocalItem(updated.id)
            merged[update.localIndex] = updated
            recordsToPersist.append(updated)
            didMutate = true
        }

        for freshIndex in plan.freshCloudIndices {
            let dto = filteredDTOs[freshIndex]
            let freshVM = makeViewModel(from: dto, blocks: [])
            if Self.isPoisonedGmailLoginItem(freshVM) {
                continue
            }
            merged.append(freshVM)
            recordsToPersist.append(freshVM)
            addedCount += 1
            didMutate = true
        }

        if didMutate {
            items = merged
            for staleID in localIDsToDeleteFromDB {
                deletePersistedItem(id: staleID)
            }
            for item in recordsToPersist {
                persist(item, includeContent: false)
            }
        }
        return addedCount
    }

    private func resolveCloudFeedSessionAdmission() async -> CloudFeedSessionAdmission? {
        if let override = cloudFeedSessionAdmissionOverride {
            return await override()
        }
        guard isAuthenticated, LiveServicesManager.isSignedIn else {
            return nil
        }
        guard let lease = try? await LiveServicesManager.requireProductAdmission() else {
            return nil
        }
        guard LiveServicesManager.hasProductAdmission(lease) else {
            return nil
        }
        let userID = lease.subject
        return CloudFeedSessionAdmission(
            userID: userID,
            isStillAdmitted: { [weak self] in
                guard let self else { return false }
                return self.isAuthenticated
                    && LiveServicesManager.isSignedIn
                    && LiveServicesManager.hasProductAdmission(lease)
                    && LiveServicesManager.currentUserID == userID
            }
        )
    }

    private func resolvedCloudFeedAPIClient(interactive: Bool) -> ReaderPodAPIClient? {
        if let override = cloudFeedAPIClientOverride {
            return override
        }
        if cloudFeedSessionAdmissionOverride != nil, let configured = cloudFeedDefaultAPIClient {
            return configured
        }
        return SubscriptionCloudSyncTransport.makeAPIClient(interactive: interactive)
    }

    /// Existing account-owned startup/foreground opportunities use the same
    /// inbox pull/merge/cursor owner without feed refresh UI or publisher I/O.
    @discardableResult
    internal func syncCloudInboxAutomatically(afterReaderClose: Bool = false) async -> Bool {
        guard !isOfflineMode, !Task.isCancelled,
              let admission = await resolveCloudFeedSessionAdmission(),
              admission.isStillAdmitted() else { return false }
        if afterReaderClose {
            guard deferredCorrectionAccountID == admission.userID else { return false }
        }
        guard !cloudInboxDrainInFlight else {
            if afterReaderClose { correctionCloseRetryRequested = true }
            return false
        }
        guard let client = resolvedCloudFeedAPIClient(interactive: false) else { return false }
        cloudInboxDrainInFlight = true
        defer { finishCloudInboxDrain() }
        let result = await fetchCloudInboxItems(using: client, admission: admission)
        guard !isOfflineMode, !Task.isCancelled, admission.isStillAdmitted(),
              case .success(let outcome) = result else { return false }
        _ = mergeCloudInboxItems(outcome.items)
        if let cursor = outcome.cursorToPersist {
            do { try cloudFeedDatabase?.saveSyncCursor(cursor) }
            catch { return false }
        }
        return true
    }

    private func finishCloudInboxDrain() {
        cloudInboxDrainInFlight = false
        if correctionCloseRetryRequested {
            correctionCloseRetryRequested = false
            Task { [weak self] in
                await self?.syncCloudInboxAutomatically(afterReaderClose: true)
            }
        }
    }

    // The correction-aware version of the existing consumer must not inherit a
    // cursor an older client advanced while ignoring the new server-owned hint.
    // Older builds still own "singleton"; the upgraded consumer uses one
    // distinct cursor row in the same database/table and replays retained hints.
    internal static let articleCorrectionSyncCursorID = "article-corrections-v1"

    private func consumeApprovedArticleCorrection(
        _ change: SyncPullChangeDTO, using client: ReaderPodAPIClient, admission: CloudFeedSessionAdmission
    ) async -> Bool {
        guard let hint = change.approvedCorrection, change.entityType == .libraryItem,
              change.operation == .upsert, change.originDeviceID == SyncPullChangeDTO.correctionOrigin,
              !Task.isCancelled, !isOfflineMode, admission.isStillAdmitted() else { return false }
        // No local edition to replace. A new device downloads the current stored
        // edition when its normal library hydration creates this exact row.
        guard let local = items.first(where: { $0.id == change.entityID }) else { return true }
        guard local.articleID == hint.articleID, local.sourceType == .web,
              local.accessState == .publicFull, !Self.isProtectedPrivateOrAuthorizedItem(local) else { return false }
        if local.contentVersion >= hint.contentVersion && Self.hasSubstantialExtractedBody(local) { return true }
        guard !isArticleCurrentlyOpen(id: local.id, articleID: local.articleID, canonicalURL: local.canonicalURL) else {
            return false
        }
        do {
            let dto: LibraryItemDTO
            do {
                dto = try await client.getLibraryItem(itemID: change.entityID)
            } catch let error as ReaderPodAPIError {
                // The owner-scoped metadata row disappeared after the server
                // delivered the hint. No existing authorized holder remains.
                switch error {
                case .serverError(let status, _), .unexpectedStatusCode(let status, _):
                    if status == 404 { return admission.isStillAdmitted() && !Task.isCancelled && !isOfflineMode }
                default: break
                }
                throw error
            }
            guard !Task.isCancelled, !isOfflineMode, admission.isStillAdmitted(),
                  dto.id == change.entityID, dto.articleID == hint.articleID,
                  dto.article.sourceType == .web, dto.article.accessState == .publicFull,
                  dto.savedVia != .authorizedWeb, dto.savedVia != .fileImport,
                  dto.savedVia != .newsletterForwarding,
                  dto.article.contentVersion >= hint.contentVersion else { return false }
            let preferMarkdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
            let content = try await client.getArticleContent(itemID: dto.id, preferMarkdown: preferMarkdown)
            guard !Task.isCancelled, !isOfflineMode, admission.isStillAdmitted(),
                  content.articleID == hint.articleID, content.contentVersion == dto.article.contentVersion,
                  let current = items.first(where: { $0.id == change.entityID }),
                  current.articleID == hint.articleID, current.accessState == .publicFull,
                  current.sourceType == .web, !Self.isProtectedPrivateOrAuthorizedItem(current),
                  !isArticleCurrentlyOpen(id: current.id, articleID: current.articleID, canonicalURL: current.canonicalURL)
            else { return false }
            // Reuse the stored-edition owner. Nothing here changes metadata,
            // locator/annotation identity or storage independently.
            applyBackgroundHydratedContent(content, for: dto, preferMarkdown: preferMarkdown)
            guard let installed = items.first(where: { $0.id == change.entityID && $0.articleID == hint.articleID }),
                  installed.contentVersion >= hint.contentVersion,
                  Self.hasSubstantialExtractedBody(installed) else { return false }
            return admission.isStillAdmitted() && !Task.isCancelled && !isOfflineMode
        } catch {
            return false
        }
    }

    private struct CloudInboxFetchOutcome: Sendable {
        let items: [LibraryItemDTO]
        let cursorToPersist: LocalSyncCursorRecord?
    }

    private func fetchCloudInboxItems(
        using client: ReaderPodAPIClient,
        admission: CloudFeedSessionAdmission
    ) async -> Result<CloudInboxFetchOutcome, Error> {
        do {
            // Drain `/v1/sync/pull` cleanly across cold start (`cursor: 0`), multi-page `hasMore`,
            // and `resyncRequired` recovery (resetting to `cursor: 0` so we converge to the true
            // server head instead of getting stuck below `min_valid_cursor`).
            let storedCursor = try? cloudFeedDatabase?.fetchSyncCursor(id: Self.articleCorrectionSyncCursorID)
            let legacyCursor = try? cloudFeedDatabase?.fetchSyncCursor()
            let deviceID = storedCursor?.deviceID ?? legacyCursor?.deviceID ?? Self.cloudSyncDeviceID()
            let isColdOrMarkedResync = (storedCursor == nil || storedCursor?.resyncRequired == true)
            var currentCursor: Int64 = isColdOrMarkedResync ? 0 : max(0, storedCursor?.lastSyncedCursor ?? 0)
            var shouldFetchInboxPages = isColdOrMarkedResync
            var latestCursorRecord: LocalSyncCursorRecord? = nil

            do {
                let maxPullPages = 10
                var pagesPulled = 0
                var didResetFromResync = false
                var latestMinValid: Int64 = storedCursor?.minValidCursor ?? 0

                while pagesPulled < maxPullPages {
                    try Task.checkCancellation()
                    let pullResp = try await client.pullSyncChanges(
                        cursor: currentCursor,
                        deviceID: deviceID,
                        limit: 200,
                        articleCorrections: true
                    )
                    guard !Task.isCancelled, admission.isStillAdmitted() else {
                        throw CancellationError()
                    }
                    pagesPulled += 1
                    latestMinValid = max(latestMinValid, pullResp.minValidCursor)
                    if currentCursor < pullResp.minValidCursor { shouldFetchInboxPages = true }

                    if pullResp.resyncRequired {
                        shouldFetchInboxPages = true
                        if !didResetFromResync && currentCursor > 0 {
                            didResetFromResync = true
                            currentCursor = 0
                            continue
                        }
                        // Cannot recover head cleanly if cursor=0 still returns resyncRequired.
                        latestCursorRecord = nil
                        break
                    }

                    let advanced = max(currentCursor, pullResp.nextCursor)
                    if pullResp.hasMore && advanced <= currentCursor {
                        // Guard against non-advancing pagination loop.
                        shouldFetchInboxPages = true
                        latestCursorRecord = nil
                        break
                    }
                    var confirmed = currentCursor
                    var deferred = false
                    for change in pullResp.changes {
                        guard change.seq > confirmed, change.seq <= advanced else {
                            throw URLError(.cannotParseResponse)
                        }
                        if change.approvedCorrection != nil {
                            guard await consumeApprovedArticleCorrection(change, using: client, admission: admission) else {
                                deferred = true
                                if admission.isStillAdmitted() {
                                    deferredCorrectionAccountID = admission.userID
                                }
                                break
                            }
                        } else if change.entityType == .libraryItem {
                            shouldFetchInboxPages = true
                        }
                        confirmed = change.seq
                    }
                    if deferred {
                        // Persist only the prefix that completed successfully. The
                        // same event stays available when the reader closes or
                        // storage/network recovers; never silently discard a hint.
                        guard !Task.isCancelled, !isOfflineMode, admission.isStillAdmitted() else {
                            throw CancellationError()
                        }
                        shouldFetchInboxPages = true
                        if confirmed > 0 {
                            latestCursorRecord = LocalSyncCursorRecord(
                                id: Self.articleCorrectionSyncCursorID, deviceID: deviceID,
                                lastSyncedCursor: confirmed, minValidCursor: latestMinValid,
                                resyncRequired: false, lastSyncedAt: Date(), updatedAt: Date()
                            )
                        }
                        break
                    }
                    currentCursor = advanced

                    if !pullResp.hasMore {
                        if deferredCorrectionAccountID == admission.userID {
                            deferredCorrectionAccountID = nil
                        }
                        latestCursorRecord = LocalSyncCursorRecord(
                            id: Self.articleCorrectionSyncCursorID,
                            deviceID: deviceID,
                            lastSyncedCursor: currentCursor,
                            minValidCursor: latestMinValid,
                            resyncRequired: false,
                            lastSyncedAt: Date(),
                            updatedAt: Date()
                        )
                        break
                    }

                    if pagesPulled >= maxPullPages {
                        // Bounded drain reached cap while more pages remain: refresh inbox and
                        // persist the highest drained seq so the next sync continues seamlessly.
                        shouldFetchInboxPages = true
                        latestCursorRecord = LocalSyncCursorRecord(
                            id: Self.articleCorrectionSyncCursorID,
                            deviceID: deviceID,
                            lastSyncedCursor: currentCursor,
                            minValidCursor: latestMinValid,
                            resyncRequired: false,
                            lastSyncedAt: Date(),
                            updatedAt: Date()
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back cleanly to direct inbox pagination without overwriting stored cursor.
                shouldFetchInboxPages = true
                latestCursorRecord = nil
            }

            guard shouldFetchInboxPages else {
                return .success(CloudInboxFetchOutcome(items: [], cursorToPersist: latestCursorRecord))
            }

            var collected: [LibraryItemDTO] = []
            var seenIDs = Set<String>()
            var seenCursors = Set<String>()
            var nextCursor: String? = nil
            var pageCount = 0
            let maxPages = 5
            let maxItems = 250

            while pageCount < maxPages, collected.count < maxItems {
                try Task.checkCancellation()
                let page = try await client.listLibraryItems(
                    query: LibraryItemsQuery(state: .inbox, cursor: nextCursor)
                )
                guard !Task.isCancelled, admission.isStillAdmitted() else {
                    throw CancellationError()
                }
                pageCount += 1
                for dto in page.items {
                    guard collected.count < maxItems else { break }
                    if seenIDs.insert(dto.id).inserted {
                        collected.append(dto)
                    }
                }
                guard let cursor = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !cursor.isEmpty,
                      seenCursors.insert(cursor).inserted else {
                    break
                }
                nextCursor = cursor
            }

            return .success(CloudInboxFetchOutcome(items: collected, cursorToPersist: latestCursorRecord))
        } catch {
            return .failure(error)
        }
    }

    private static func cloudSyncDeviceID() -> String {
        let key = "readerpod.sync.device_id.v1"
        if let existing = UserDefaults.standard.string(forKey: key), existing.count >= 8 {
            return existing
        }
        let generated = "ios-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// Clears cached cloud hydration timestamps when signed out so a subsequent sign-in hydrates immediately.
    func resetCloudSubscriptionHydrationState() {
        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        tracker.lastHydratedUserID = nil
        tracker.lastHydratedAt = nil
        tracker.lastKnownSubscriptionCount = 0
        tracker.pendingUnfollowCounts.removeAll()
        tracker.unfollowedEpochByFeedKey.removeAll()
        tracker.unfollowedEpochByID.removeAll()
    }

    @discardableResult
    internal func mergeCloudFeedSubscriptions(
        _ remoteSubscriptions: [FeedSubscriptionDTO],
        fetchedAtEpoch: UInt64? = nil
    ) -> Int {
        guard !remoteSubscriptions.isEmpty else { return 0 }

        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        var merged = subscriptions
        var indexByID: [String: Int] = [:]
        var indexByFeedKey: [String: Int] = [:]
        indexByID.reserveCapacity(merged.count)
        indexByFeedKey.reserveCapacity(merged.count)

        for (index, existing) in merged.enumerated() {
            let existingIDKey = existing.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !existingIDKey.isEmpty, indexByID[existingIDKey] == nil {
                indexByID[existingIDKey] = index
            }
            let existingFeedKey = AuthorIdentityMatcher.normalizedFeedURL(existing.feedURL)
            if !existingFeedKey.isEmpty, indexByFeedKey[existingFeedKey] == nil {
                indexByFeedKey[existingFeedKey] = index
            }
        }

        var seenRemoteFeedKeys: Set<String> = []
        var didMutate = false
        var addedCount = 0

        for remote in remoteSubscriptions {
            let trimmedID = remote.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedFeedURL = remote.feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, !trimmedFeedURL.isEmpty else { continue }

            let normalizedFeedKey = AuthorIdentityMatcher.normalizedFeedURL(trimmedFeedURL)
            guard !normalizedFeedKey.isEmpty else { continue }
            guard seenRemoteFeedKeys.insert(normalizedFeedKey).inserted else { continue }

            let idKey = trimmedID.lowercased()
            if (tracker.pendingUnfollowCounts[normalizedFeedKey] ?? 0) > 0 {
                continue
            }
            if let fetchedAtEpoch {
                if let unfollowEpoch = tracker.unfollowedEpochByFeedKey[normalizedFeedKey],
                   unfollowEpoch > fetchedAtEpoch {
                    continue
                }
                if let unfollowEpoch = tracker.unfollowedEpochByID[idKey],
                   unfollowEpoch > fetchedAtEpoch {
                    continue
                }
            }

            let resolvedSiteDomain: String = {
                if let siteURL = remote.siteURL?.trimmingCharacters(in: .whitespacesAndNewlines), !siteURL.isEmpty {
                    let domainFromSite = AuthorIdentityMatcher.normalizedDomain(from: siteURL)
                    if !domainFromSite.isEmpty {
                        return domainFromSite
                    }
                }
                return AuthorIdentityMatcher.normalizedDomain(from: trimmedFeedURL)
            }()
            let cleanedRemoteTitle = remote.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle: String = {
                if !cleanedRemoteTitle.isEmpty {
                    return cleanedRemoteTitle
                }
                if !resolvedSiteDomain.isEmpty {
                    return resolvedSiteDomain
                }
                return trimmedFeedURL
            }()
            let mappedStatus = Self.mapRemoteFeedStatus(remote.status)

            if let existingIndex = indexByID[idKey] ?? indexByFeedKey[normalizedFeedKey] {
                let existing = merged[existingIndex]
                let existingTitle = existing.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let existingIsPlaceholderTitle = existingTitle.isEmpty
                    || existingTitle.caseInsensitiveCompare(existing.siteDomain) == .orderedSame
                let remoteIsMeaningfulTitle = !cleanedRemoteTitle.isEmpty
                    && cleanedRemoteTitle.caseInsensitiveCompare(trimmedFeedURL) != .orderedSame
                    && cleanedRemoteTitle.caseInsensitiveCompare(resolvedSiteDomain) != .orderedSame
                let finalTitle = (existingIsPlaceholderTitle && remoteIsMeaningfulTitle) ? cleanedRemoteTitle : existing.title
                let finalSiteDomain = existing.siteDomain.isEmpty ? resolvedSiteDomain : existing.siteDomain
                let adoptsServerID = existing.id.caseInsensitiveCompare(trimmedID) != .orderedSame
                    && UUID(uuidString: trimmedID) != nil
                let finalID = adoptsServerID ? trimmedID : existing.id

                // Apply authoritative server health & Spec 011 cloud-sync metadata cleanly.
                let updated = FeedSubscriptionItem(
                    id: finalID,
                    feedURL: existing.feedURL,
                    title: finalTitle,
                    siteDomain: finalSiteDomain,
                    status: mappedStatus,
                    lastErrorCode: remote.lastErrorCode,
                    consecutiveFailures: remote.consecutiveFailures,
                    unreadInboxCount: existing.unreadInboxCount,
                    sourceKind: existing.sourceKind,
                    authorID: existing.authorID,
                    feedID: existing.feedID,
                    authorAvatarURL: existing.authorAvatarURL,
                    feedSourceID: remote.feedSourceID ?? existing.feedSourceID,
                    siteURL: remote.siteURL ?? existing.siteURL,
                    routeKind: remote.routeKind ?? existing.routeKind,
                    pollCadenceTier: remote.pollCadenceTier ?? existing.pollCadenceTier,
                    pollIntervalMinutes: remote.pollIntervalMinutes ?? existing.pollIntervalMinutes,
                    lastPolledAt: remote.lastPolledAt ?? existing.lastPolledAt,
                    nextPollAt: remote.nextPollAt ?? existing.nextPollAt
                )
                if updated != existing {
                    merged[existingIndex] = updated
                    indexByID[finalID.lowercased()] = existingIndex
                    didMutate = true
                }
                continue
            }

            let newItem = FeedSubscriptionItem(
                id: trimmedID,
                feedURL: trimmedFeedURL,
                title: resolvedTitle,
                siteDomain: resolvedSiteDomain,
                status: mappedStatus,
                lastErrorCode: remote.lastErrorCode,
                consecutiveFailures: remote.consecutiveFailures,
                feedSourceID: remote.feedSourceID,
                siteURL: remote.siteURL,
                routeKind: remote.routeKind,
                pollCadenceTier: remote.pollCadenceTier,
                pollIntervalMinutes: remote.pollIntervalMinutes,
                lastPolledAt: remote.lastPolledAt,
                nextPollAt: remote.nextPollAt
            )
            let newIndex = merged.count
            merged.append(newItem)
            indexByID[idKey] = newIndex
            indexByFeedKey[normalizedFeedKey] = newIndex
            didMutate = true
            addedCount += 1
        }

        if didMutate {
            subscriptions = merged
        }
        return addedCount
    }

    private static func mapRemoteFeedStatus(
        _ remoteStatus: ReaderPodCore.FeedSubscriptionStatus
    ) -> FeedSubscriptionStatus {
        switch remoteStatus {
        case .active:
            return .active
        case .paused:
            return .paused
        case .error:
            return .error
        }
    }

    private static func httpStatusCode(from error: ReaderPodAPIError) -> Int? {
        switch error {
        case .serverError(let statusCode, _), .unexpectedStatusCode(let statusCode, _):
            return statusCode
        case .invalidURL, .invalidIdempotencyKey, .missingAuthToken, .invalidHTTPResponse, .decodingFailed:
            return nil
        }
    }

    private static func isAuthenticationAPIError(_ error: ReaderPodAPIError) -> Bool {
        if case .missingAuthToken = error {
            return true
        }
        guard let code = httpStatusCode(from: error) else { return false }
        return code == 401 || code == 403
    }

    private static func shouldResolveRemoteSubscriptionID(after error: ReaderPodAPIError) -> Bool {
        guard let code = httpStatusCode(from: error) else { return false }
        return code == 404 || code == 422
    }
}
