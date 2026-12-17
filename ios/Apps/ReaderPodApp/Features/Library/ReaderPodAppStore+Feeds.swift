import Foundation
import ReaderPodCore

/// Each sign-in (even a return to the same account) starts a fresh lease.
/// A guest is a positive device identity, not a nil-owner fallback.
struct FeedLease: Equatable, Sendable {
    let scope: LibraryScope
    let epoch: UUID
}

struct FeedWorkspace {
    var lease: FeedLease?
    var generation: String?
    var rows: [FeedSubscriptionItem] = []
    var journal = FeedSyncJournal()
    var undo: FeedSubscriptionItem?
    var sending = false
    var restoring = false
    var hasLegacy = false
    var syncFailed = false
    var activeIDs: Set<String> { Set(rows.map(\.id)) }
}

private struct FeedArchive: Codable {
    let subscriptions: [PersistedSubscriptionDTO]
    let journal: FeedSyncJournal
}

extension ReaderPodAppStore {
    var currentFeedLease: FeedLease? {
        guard let lease = feedWorkspace.lease, lease.scope == localLibraryScope else { return nil }
        return lease
    }

    func stillFollowing(_ id: String, url: String, lease: FeedLease) -> Bool {
        !Task.isCancelled && lease == currentFeedLease && subscriptions.contains {
            $0.id == id && $0.feedURL == url && $0.status != .paused
        }
    }

    var followingNotice: String? {
        guard let lease = currentFeedLease else { return nil }
        if lease.scope == .device && feedWorkspace.hasLegacy {
            return "Older follows on this device are kept separate because their account is unknown. Add a source again to follow it here."
        }
        if feedWorkspace.journal.hasUnconfirmedRemoval(active: feedWorkspace.activeIDs) {
            return "Removed on this device. The server hasn’t confirmed the original follow, so it may still be active elsewhere."
        }
        if feedWorkspace.syncFailed {
            return "The change is saved here. Follow sync hasn’t finished. Try again when connected."
        }
        return nil
    }

    func loadFeedWorkspace(seed: [FeedSubscriptionItem] = [], force: Bool = false) {
        if !force && currentFeedLease != nil { return }
        feedWorkspace = FeedWorkspace()
        isRefreshingFeeds = false
        guard let scope = localLibraryScope, let database = libraryStore?.database else { return }
        do {
            let saved = try database.feedSnapshot(scope)
            var workspace = FeedWorkspace()
            workspace.lease = FeedLease(scope: scope, epoch: UUID())
            workspace.generation = saved.generation
            if let payload = saved.payload {
                let catalog = try JSONDecoder().decode(FeedArchive.self, from: payload)
                workspace.rows = catalog.subscriptions.map { $0.toModel() }
                workspace.journal = catalog.journal
            }
            // No v1 payload is imported, exposed, posted, or deleted. There
            // was no owner provenance in the shared preferences key.
            if scope == .device, ReaderPodLocalStorage.current.canReadLegacyDevelopmentDefaults,
               let data = UserDefaults.standard.data(forKey: Self.subscriptionsDefaultsKey) {
                workspace.hasLegacy = !data.isEmpty && data != Data("[]".utf8)
            }
            feedWorkspace = workspace
            if saved.payload == nil && !seed.isEmpty {
                _ = updateFeedRows(seed)
            }
        } catch {
            bannerMessage = "Followed sources couldn’t be loaded. The saved copy hasn’t been changed."
        }
    }

    /// Commit the next rows and any follow/unfollow intent before publishing.
    @discardableResult
    func updateFeedRows(
        _ rows: [FeedSubscriptionItem], follow: FeedSubscriptionItem? = nil,
        removing: FeedSubscriptionItem? = nil, clear: [LocalLibraryRecord]? = nil,
        journal: FeedSyncJournal? = nil
    ) -> FeedCommit? {
        guard let lease = currentFeedLease, let database = libraryStore?.database else { return nil }
        var next = feedWorkspace
        if let journal { next.journal = journal }
        next.rows = rows
        if let follow {
            guard rows.contains(follow), removing == nil else { return nil }
            if case .account = lease.scope, apiClient != nil {
                next.journal.follow(id: follow.id, url: follow.feedURL)
            }
            next.undo = nil
        }
        if let removing {
            guard feedWorkspace.rows.contains(removing), !next.activeIDs.contains(removing.id) else { return nil }
            next.undo = removing
        }
        next.journal.reconcile(active: next.activeIDs)
        let value = FeedArchive(
            subscriptions: next.rows.map(PersistedSubscriptionDTO.init(from:)),
            journal: next.journal
        )
        do {
            let result = try database.commitFeedSnapshot(
                JSONEncoder().encode(value), scope: lease.scope, expected: next.generation,
                clearSubscription: clear != nil ? removing?.id : nil, candidates: clear ?? []
            )
            next.generation = result.generation
            feedWorkspace = next
            if follow != nil || removing != nil { queueFeedDelivery() }
            return result
        } catch {
            // A rotated account or a newer writer wins. Never let a stale
            // didSet overwrite a freshly reloaded catalog.
            loadFeedWorkspace(force: true)
            bannerMessage = "Couldn’t save this change. Check your followed sources and try again."
            return nil
        }
    }

    func queueFeedDelivery() {
        guard !feedWorkspace.sending, !isOfflineMode, apiClient != nil,
              let lease = currentFeedLease, case .account(let owner) = lease.scope,
              signedReadingOwner == owner, let epoch = readingEpoch,
              feedWorkspace.journal.next(active: feedWorkspace.activeIDs) != nil else { return }
        feedWorkspace.sending = true
        Task { [weak self] in await self?.deliverFollows(lease: lease, epoch: epoch) }
    }

    private func deliverFollows(lease: FeedLease, epoch: UUID) async {
        defer { if lease == currentFeedLease { feedWorkspace.sending = false } }
        func current() -> Bool {
            !Task.isCancelled && !isOfflineMode && lease == currentFeedLease &&
            epoch == readingEpoch && signedReadingOwner == lease.scope.owner
        }
        guard current(), let apiClient else { return }
        do {
            let pinned = try await apiClient.authorizedSnapshot()
            while current(), let operation = feedWorkspace.journal.next(active: feedWorkspace.activeIDs) {
                var issued = feedWorkspace.journal
                try issued.markIssued(operation, active: feedWorkspace.activeIDs)
                guard updateFeedRows(subscriptions, journal: issued) != nil, current() else { return }
                let acknowledgement: String?
                switch operation {
                case .follow(_, let url):
                    acknowledgement = try await pinned.subscribeFeed(feedURL: url).id
                case .unfollow(_, let receipt):
                    do {
                        try await pinned.unsubscribeFeed(subscriptionID: receipt)
                    } catch ReaderPodAPIError.serverError(statusCode: 404, error: let error)
                        where error.code == "not_found" {
                        // The exact owned subscription is already absent.
                    }
                    acknowledgement = nil
                }
                guard current() else { return }
                var acknowledged = feedWorkspace.journal
                try acknowledged.acknowledge(operation, receiptID: acknowledgement, active: feedWorkspace.activeIDs)
                guard updateFeedRows(subscriptions, journal: acknowledged) != nil else { return }
            }
            if current() { feedWorkspace.syncFailed = false }
        } catch {
            if current() { feedWorkspace.syncFailed = true }
        }
    }
}
