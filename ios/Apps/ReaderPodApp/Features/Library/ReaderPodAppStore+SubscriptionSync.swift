import Foundation
import os
import ReaderPodCore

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
        guard isAuthenticated, LiveServicesManager.isSignedIn, !isOfflineMode else {
            return
        }

        let currentUserID = LiveServicesManager.currentUserID
        let tracker = SubscriptionCloudSyncTracker.shared.entry(for: self)
        guard !tracker.isHydrating else {
            return
        }

        let localStoreWasWiped = subscriptions.isEmpty && tracker.lastKnownSubscriptionCount > 0
        if !force,
           !localStoreWasWiped,
           tracker.lastHydratedUserID == currentUserID,
           let lastHydratedAt = tracker.lastHydratedAt,
           Date().timeIntervalSince(lastHydratedAt) < Self.cloudSubscriptionHydrationCooldownSeconds {
            return
        }

        let fetchEpoch = tracker.mutationEpoch
        tracker.isHydrating = true
        defer { tracker.isHydrating = false }

        let client = SubscriptionCloudSyncTransport.makeAPIClient(interactive: force)
        let remoteSubscriptions: [FeedSubscriptionDTO]
        do {
            remoteSubscriptions = try await client.listFeedSubscriptions()
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return
            }
            subscriptionSyncLogger.warning(
                "Failed to hydrate cloud RSS subscriptions: \(error.localizedDescription, privacy: .public)"
            )
            return
        }

        // Fail-closed: verify user did not sign out or switch accounts while the request was in flight.
        guard !Task.isCancelled,
              isAuthenticated,
              LiveServicesManager.isSignedIn,
              LiveServicesManager.currentUserID == currentUserID else {
            return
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

            let siteDomain = AuthorIdentityMatcher.normalizedDomain(from: trimmedFeedURL)
            let cleanedRemoteTitle = remote.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle: String = {
                if !cleanedRemoteTitle.isEmpty {
                    return cleanedRemoteTitle
                }
                if !siteDomain.isEmpty {
                    return siteDomain
                }
                return trimmedFeedURL
            }()
            let mappedStatus = Self.mapRemoteFeedStatus(remote.status)

            if let existingIndex = indexByID[idKey] ?? indexByFeedKey[normalizedFeedKey] {
                let existingTitle = merged[existingIndex].title.trimmingCharacters(in: .whitespacesAndNewlines)
                let existingIsPlaceholderTitle = existingTitle.isEmpty
                    || existingTitle.caseInsensitiveCompare(merged[existingIndex].siteDomain) == .orderedSame
                let remoteIsMeaningfulTitle = !cleanedRemoteTitle.isEmpty
                    && cleanedRemoteTitle.caseInsensitiveCompare(trimmedFeedURL) != .orderedSame
                    && cleanedRemoteTitle.caseInsensitiveCompare(siteDomain) != .orderedSame
                if existingIsPlaceholderTitle && remoteIsMeaningfulTitle {
                    merged[existingIndex].title = cleanedRemoteTitle
                    didMutate = true
                }
                continue
            }

            let newItem = FeedSubscriptionItem(
                id: trimmedID,
                feedURL: trimmedFeedURL,
                title: resolvedTitle,
                siteDomain: siteDomain,
                status: mappedStatus,
                lastErrorCode: remote.lastErrorCode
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
