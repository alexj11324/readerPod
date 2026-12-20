import Foundation
import Observation
import ReaderPodCore

// MARK: - Canonical Directory Matching & Async Follow on ReaderPodAppStore

@MainActor
public extension ReaderPodAppStore {
    /// Matches an existing subscription against a curated directory item by canonical feed URL,
    /// direct fallback feed URL, or canonical author ID.
    func matchingSubscription(for item: FeedDirectoryItemDTO) -> FeedSubscriptionItem? {
        let primaryKey = AuthorIdentityMatcher.normalizedFeedURL(item.feedURL)
        let fallbackKey = item.fallbackFeedURL.map(AuthorIdentityMatcher.normalizedFeedURL)
        let authorID = item.authorID?.lowercased()
        return subscriptions.first { sub in
            let subKey = AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL)
            if !primaryKey.isEmpty, subKey == primaryKey { return true }
            if let fallbackKey, !fallbackKey.isEmpty, subKey == fallbackKey { return true }
            if let authorID, !authorID.isEmpty, sub.authorID?.lowercased() == authorID { return true }
            return false
        }
    }

    /// Follows a single curated directory source with honest failure reporting (never silent failure).
    /// - When signed in with an active product read lease, validates and ingests live entries via
    ///   `RSSFeedFetcher` (Edge `/v1/feeds/fetch` + fallback) before marking the row followed.
    /// - When offline, fails cleanly with `.offline`.
    /// - When running in an unauthenticated local preview session without a product read lease,
    ///   subscribes via `subscribeFeed` preserving full directory metadata.
    func followDirectorySource(
        _ item: FeedDirectoryItemDTO,
        rsshubEnabled: Bool
    ) async -> Result<FeedSubscriptionItem, Error> {
        if let existing = matchingSubscription(for: item) {
            return .success(existing)
        }
        guard item.isAvailable(rsshubEnabled: rsshubEnabled) else {
            return .failure(RSSFeedFetcherError.invalidURL)
        }
        let targetURL = item.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        guard let normalizedFeedURL = FeedURLValidator.normalizedFeedURL(targetURL, allowBareDomain: false) else {
            return .failure(RSSFeedFetcherError.invalidURL)
        }
        if isOfflineMode {
            return .failure(
                RSSFeedFetcherError.categorized(
                    category: .offline,
                    upstreamStatus: nil,
                    retryAfterSeconds: nil,
                    requestID: nil
                )
            )
        }

        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: isOfflineMode)
        let resolvedKind = item.resolvedFollowedSourceKind
        let telemetrySourceType: ReliabilitySourceType = (resolvedKind == .newsletter) ? .newsletter : .rss
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: telemetrySourceType,
            networkState: networkState
        )

        let resolvedWriterAvatar = resolvedKind == .writer
            ? (item.resolvedIconURL?.absoluteString ?? AuthorAvatarCache.url(
                authorID: item.canonicalAuthorID,
                authorName: item.title,
                domain: item.siteDomain
            )?.absoluteString)
            : nil

        guard LiveServicesManager.productReadLease != nil else {
            let subscribed = subscribeFeed(
                urlString: normalizedFeedURL,
                title: item.title,
                sourceKind: resolvedKind,
                authorID: resolvedKind == .writer ? item.canonicalAuthorID : item.authorID,
                authorAvatarURL: resolvedWriterAvatar,
                siteDomainOverride: item.siteDomain,
                fallbackFeedURL: item.fallbackFeedURL,
                telemetryTimer: timer
            )
            if subscribed, let created = matchingSubscription(for: item) {
                return .success(created)
            }
            return .failure(RSSFeedFetcherError.invalidURL)
        }

        do {
            let parsed = try await RSSFeedFetcher.shared.fetchFeed(
                from: normalizedFeedURL,
                maxEntries: 12,
                fallbackFeedURL: item.fallbackFeedURL
            )
            try Task.checkCancellation()

            let cleanHost = AuthorIdentityMatcher.normalizedDomain(from: item.siteDomain)
            let resolvedDomain = cleanHost.isEmpty
                ? (FeedURLValidator.siteDomain(forFeedURL: normalizedFeedURL) ?? "")
                : cleanHost
            let cleanAuthorID = item.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let effectiveAuthorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil

            let subscription: FeedSubscriptionItem
            if let existingIdx = subscriptions.firstIndex(where: { sub in
                let subKey = AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL)
                let targetKey = AuthorIdentityMatcher.normalizedFeedURL(normalizedFeedURL)
                if subKey == targetKey { return true }
                if let fallback = item.fallbackFeedURL,
                   !fallback.isEmpty,
                   subKey == AuthorIdentityMatcher.normalizedFeedURL(fallback) {
                    return true
                }
                if let effectiveAuthorID, sub.authorID?.lowercased() == effectiveAuthorID {
                    return true
                }
                return false
            }) {
                subscriptions[existingIdx].status = .active
                subscriptions[existingIdx].consecutiveFailures = 0
                subscriptions[existingIdx].lastErrorCode = nil
                subscription = subscriptions[existingIdx]
            } else {
                let newSub = FeedSubscriptionItem(
                    feedURL: normalizedFeedURL,
                    title: item.title,
                    siteDomain: resolvedDomain,
                    status: .active,
                    sourceKind: resolvedKind,
                    authorID: resolvedKind == .writer ? (effectiveAuthorID ?? item.canonicalAuthorID) : effectiveAuthorID,
                    authorAvatarURL: resolvedWriterAvatar
                )
                subscriptions.insert(newSub, at: 0)
                subscription = newSub
            }

            let inserted = ingestAlreadyParsedFeed(
                parsed,
                subscriptionID: subscription.id,
                resolvedFeedURL: normalizedFeedURL
            )
            LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                durationMS: timer.elapsedMilliseconds(),
                itemsAdded: inserted,
                networkState: ReliabilityNetworkState(isOffline: isOfflineMode)
            )

            Task { [weak self] in
                await self?.syncFollowFeedToCloud(feedURL: normalizedFeedURL)
            }

            let finalSub = subscriptions.first(where: { $0.id == subscription.id }) ?? subscription
            return .success(finalSub)
        } catch is CancellationError {
            return .failure(CancellationError())
        } catch {
            let errCategory: ReliabilityErrorCategory = {
                if let rssErr = error as? RSSFeedFetcherError, case .httpError(let code) = rssErr {
                    return .fromHTTPStatus(code)
                }
                return ReliabilityErrorCategory.classify(error)
            }()
            LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                errorCategory: errCategory,
                durationMS: timer.elapsedMilliseconds(),
                networkState: ReliabilityNetworkState(isOffline: isOfflineMode)
            )
            return .failure(error)
        }
    }
}

// MARK: - Starter Pack Batch Subscription State Machine

public enum StarterPackRowState: Equatable, Sendable {
    case alreadyFollowed
    case idle(selected: Bool)
    case subscribing
    case followed
    case failed(message: String, selected: Bool)

    public var isFollowed: Bool {
        switch self {
        case .alreadyFollowed, .followed:
            return true
        case .idle, .subscribing, .failed:
            return false
        }
    }

    public var isSelected: Bool {
        switch self {
        case .idle(let selected), .failed(_, let selected):
            return selected
        case .alreadyFollowed, .subscribing, .followed:
            return false
        }
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    public var errorMessage: String? {
        if case .failed(let message, _) = self { return message }
        return nil
    }
}

public struct StarterPackBatchResult: Equatable, Sendable {
    public let attemptedCount: Int
    public let succeededCount: Int
    public let failedCount: Int
    public let primaryFailureCategory: AppNetworkErrorCategory?

    public init(
        attemptedCount: Int,
        succeededCount: Int,
        failedCount: Int,
        primaryFailureCategory: AppNetworkErrorCategory? = nil
    ) {
        self.attemptedCount = attemptedCount
        self.succeededCount = succeededCount
        self.failedCount = failedCount
        self.primaryFailureCategory = primaryFailureCategory
    }

    public var isCompleteSuccess: Bool {
        attemptedCount > 0 && failedCount == 0 && succeededCount == attemptedCount
    }

    public var isPartialFailure: Bool {
        succeededCount > 0 && failedCount > 0
    }

    public var isTotalFailure: Bool {
        attemptedCount > 0 && succeededCount == 0 && failedCount > 0
    }
}

/// Manages selection, already-followed counting, bounded-concurrency batch subscriptions,
/// live per-row progress, and partial-failure retry for a single `FeedStarterPackDTO`.
@Observable
@MainActor
public final class StarterPackBatchCoordinator {
    public static let defaultMaxConcurrency = 3

    public let pack: FeedStarterPackDTO
    public let items: [FeedDirectoryItemDTO]

    public private(set) var rowStates: [String: StarterPackRowState]
    public private(set) var isSubscribing: Bool = false
    public private(set) var completedInBatch: Int = 0
    public private(set) var totalInBatch: Int = 0
    public private(set) var lastBatchResult: StarterPackBatchResult? = nil

    public init(
        pack: FeedStarterPackDTO,
        rsshubEnabled: Bool,
        isAlreadyFollowed: (FeedDirectoryItemDTO) -> Bool
    ) {
        self.pack = pack
        let available = pack.availableItems(rsshubEnabled: rsshubEnabled)
        self.items = available

        var initialStates: [String: StarterPackRowState] = [:]
        initialStates.reserveCapacity(available.count)
        for item in available {
            initialStates[item.id] = isAlreadyFollowed(item) ? .alreadyFollowed : .idle(selected: true)
        }
        self.rowStates = initialStates
    }

    public var totalCount: Int { items.count }

    public var followedCount: Int {
        items.reduce(0) { count, item in
            count + (state(for: item.id).isFollowed ? 1 : 0)
        }
    }

    public var allFollowed: Bool {
        !items.isEmpty && followedCount == items.count
    }

    public var unfollowedItems: [FeedDirectoryItemDTO] {
        items.filter { !state(for: $0.id).isFollowed }
    }

    public var selectedItemsToFollow: [FeedDirectoryItemDTO] {
        items.filter { state(for: $0.id).isSelected }
    }

    public var allUnfollowedSelected: Bool {
        let unfollowed = unfollowedItems
        return !unfollowed.isEmpty && selectedItemsToFollow.count == unfollowed.count
    }

    public var hasOnlyFailedSelected: Bool {
        let selected = selectedItemsToFollow
        return !selected.isEmpty && selected.allSatisfy { state(for: $0.id).isFailed }
    }

    public func state(for itemID: String) -> StarterPackRowState {
        rowStates[itemID] ?? .idle(selected: false)
    }

    /// Reconciles row states when external subscription mutations occur while idle.
    public func syncExternalFollowedState(isAlreadyFollowed: (FeedDirectoryItemDTO) -> Bool) {
        guard !isSubscribing else { return }
        for item in items {
            let currentlyFollowed = isAlreadyFollowed(item)
            switch state(for: item.id) {
            case .alreadyFollowed, .followed:
                if !currentlyFollowed {
                    rowStates[item.id] = .idle(selected: true)
                }
            case .idle, .failed:
                if currentlyFollowed {
                    rowStates[item.id] = .alreadyFollowed
                }
            case .subscribing:
                break
            }
        }
    }

    public func toggleSelection(for itemID: String) {
        guard !isSubscribing else { return }
        switch state(for: itemID) {
        case .idle(let selected):
            rowStates[itemID] = .idle(selected: !selected)
        case .failed(let message, let selected):
            rowStates[itemID] = .failed(message: message, selected: !selected)
        case .alreadyFollowed, .subscribing, .followed:
            break
        }
    }

    public func selectAllUnfollowed() {
        guard !isSubscribing else { return }
        for item in items {
            switch state(for: item.id) {
            case .idle:
                rowStates[item.id] = .idle(selected: true)
            case .failed(let message, _):
                rowStates[item.id] = .failed(message: message, selected: true)
            case .alreadyFollowed, .subscribing, .followed:
                break
            }
        }
    }

    public func deselectAllUnfollowed() {
        guard !isSubscribing else { return }
        for item in items {
            switch state(for: item.id) {
            case .idle:
                rowStates[item.id] = .idle(selected: false)
            case .failed(let message, _):
                rowStates[item.id] = .failed(message: message, selected: false)
            case .alreadyFollowed, .subscribing, .followed:
                break
            }
        }
    }

    /// Executes batch follow over all currently selected unfollowed items using structured
    /// concurrency bounded to `maxConcurrency` (default 3) concurrent subscriptions at a time.
    @discardableResult
    public func followSelected(
        maxConcurrency: Int = StarterPackBatchCoordinator.defaultMaxConcurrency,
        subscribe: @escaping @Sendable (FeedDirectoryItemDTO) async -> Result<Void, Error>
    ) async -> StarterPackBatchResult {
        guard !isSubscribing else {
            return lastBatchResult ?? StarterPackBatchResult(attemptedCount: 0, succeededCount: 0, failedCount: 0)
        }
        let targets = selectedItemsToFollow
        guard !targets.isEmpty else {
            return StarterPackBatchResult(attemptedCount: 0, succeededCount: 0, failedCount: 0)
        }

        isSubscribing = true
        completedInBatch = 0
        totalInBatch = targets.count
        lastBatchResult = nil
        defer {
            isSubscribing = false
        }

        let concurrency = max(1, min(maxConcurrency, targets.count))
        var succeededCount = 0
        var failedCount = 0
        var firstFailureCategory: AppNetworkErrorCategory? = nil

        await withTaskGroup(of: (String, Result<Void, Error>).self) { group in
            var nextIndex = 0

            while nextIndex < concurrency && !Task.isCancelled {
                let item = targets[nextIndex]
                nextIndex += 1
                rowStates[item.id] = .subscribing
                group.addTask {
                    let result = await subscribe(item)
                    return (item.id, result)
                }
            }

            for await (itemID, result) in group {
                completedInBatch += 1
                switch result {
                case .success:
                    rowStates[itemID] = .followed
                    succeededCount += 1
                case .failure(let error):
                    if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                        rowStates[itemID] = .idle(selected: true)
                    } else {
                        if firstFailureCategory == nil {
                            firstFailureCategory = AppNetworkErrorCategory.classify(
                                error,
                                isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                            )
                        }
                        rowStates[itemID] = .failed(
                            message: ReaderPodAppStore.friendlyFeedErrorMessage(for: error),
                            selected: true
                        )
                        failedCount += 1
                    }
                }
                if nextIndex < targets.count && !Task.isCancelled {
                    let nextItem = targets[nextIndex]
                    nextIndex += 1
                    rowStates[nextItem.id] = .subscribing
                    group.addTask {
                        let nextResult = await subscribe(nextItem)
                        return (nextItem.id, nextResult)
                    }
                }
            }
        }

        // Restore any rows that never started due to parent cancellation.
        for item in targets where state(for: item.id) == .subscribing {
            rowStates[item.id] = .idle(selected: true)
        }

        let outcome = StarterPackBatchResult(
            attemptedCount: succeededCount + failedCount,
            succeededCount: succeededCount,
            failedCount: failedCount,
            primaryFailureCategory: firstFailureCategory
        )
        if outcome.attemptedCount > 0 {
            lastBatchResult = outcome
        }
        return outcome
    }
}
