import Foundation
import ReaderPodCore

/// Captured at the user action, not after Task scheduling or a token refresh.
struct FeedRestoreTicket: Equatable, Sendable {
    let lease: FeedLease
    let generation: String?
    let readingEpoch: UUID

    func matches(_ workspace: FeedWorkspace, owner: String?, epoch: UUID?) -> Bool {
        guard case .account(let key) = lease.scope, !key.isEmpty else { return false }
        return owner == key && readingEpoch == epoch && workspace.lease == lease
            && workspace.generation == generation
    }
}

struct FeedRecovery {
    let rows: [FeedSubscriptionItem]
    let journal: FeedSyncJournal
    let added: Int
    let skipped: Int

    static func idle(_ workspace: FeedWorkspace) -> Bool {
        let active = workspace.activeIDs
        return !workspace.sending && workspace.journal.next(active: active) == nil
            && !workspace.journal.hasUnconfirmedRemoval(active: active)
    }

    /// An authoritative listing can recover missing subscriptions. It cannot
    /// reclaim older local rows, discard local preferences, or infer unfollows.
    init(
        listing: [FeedSubscriptionDTO], workspace: FeedWorkspace,
        ticket: FeedRestoreTicket, owner: String?, epoch: UUID?
    ) throws {
        guard ticket.matches(workspace, owner: owner, epoch: epoch), Self.idle(workspace) else {
            throw LibrarySyncError.staleCommit
        }
        var proposed = workspace.rows
        var next = workspace.journal
        let known = next.acknowledgedIDs
        let localKeys = Set(workspace.rows.compactMap { FollowActionIdentity.key($0.feedURL) })
        var ids = Set<UUID>()
        var keys = Set<String>()
        var localIDs = workspace.activeIDs
        var additions: [String: FeedSubscriptionDTO] = [:]
        var ambiguous = 0
        for dto in listing {
            guard let id = UUID(uuidString: dto.id), ids.insert(id).inserted,
                  let host = ShareHandoff.webURL(dto.feedURL)?.host?.lowercased(),
                  let key = FollowActionIdentity.key(dto.feedURL), keys.insert(key).inserted,
                  let status = FeedSubscriptionStatus(rawValue: dto.status.rawValue) else {
                throw LibrarySyncError.invalidPage
            }
            if known.contains(id.uuidString.lowercased()) { continue }
            // A URL alone does not prove that an existing local subscription
            // is the same save or can be used to delete the server's copy.
            if localKeys.contains(key) {
                ambiguous += 1
                continue
            }
            let title = dto.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let row = FeedSubscriptionItem(
                feedURL: dto.feedURL,
                title: title.isEmpty || ShareHandoff.webURL(title) != nil ? host : title,
                siteDomain: host, status: status, lastErrorCode: dto.lastErrorCode,
                sourceKind: .feed
            )
            guard localIDs.insert(row.id).inserted else { throw LibrarySyncError.staleCommit }
            proposed.append(row)
            additions[row.id] = dto
        }
        try next.restore(additions)
        rows = proposed
        journal = next
        added = additions.count
        skipped = ambiguous
    }
}

enum FeedRestoreOutcome {
    case restored(Int)
    case notice(String)
}

extension ReaderPodAppStore {
    var feedRestoreTicket: FeedRestoreTicket? {
        guard apiClient != nil, let lease = currentFeedLease, case .account(let owner) = lease.scope,
              signedReadingOwner == owner, let epoch = readingEpoch else { return nil }
        return FeedRestoreTicket(lease: lease, generation: feedWorkspace.generation, readingEpoch: epoch)
    }

    /// Explicit GET only. No follow, unsubscribe, refresh, third-party fetch,
    /// or migration of unproven device data is implied by this action.
    func restoreFollowedSources(_ ticket: FeedRestoreTicket) async -> FeedRestoreOutcome? {
        guard !Task.isCancelled, let client = apiClient, ticket == feedRestoreTicket,
              !feedWorkspace.restoring else { return nil }
        let busy = FeedRestoreOutcome.notice("Sources are still syncing. Try again when sync finishes.")
        guard !isOfflineMode else { return .notice("Connect to the internet to restore your sources.") }
        guard FeedRecovery.idle(feedWorkspace), !isRefreshingFeeds else { return busy }
        feedWorkspace.restoring = true
        defer { if ticket.lease == feedWorkspace.lease { feedWorkspace.restoring = false } }
        func authorized() -> Bool {
            acceptsFeedResult(ticket.lease) && ticket.readingEpoch == readingEpoch &&
                signedReadingOwner == ticket.lease.scope.owner
        }
        do {
            let pinned = try await client.authorizedSnapshot()
            guard authorized() else { return nil }
            guard !isOfflineMode, ticket == feedRestoreTicket else { return busy }
            let listing = try await pinned.listFeedSubscriptions()
            guard authorized() else { return nil }
            guard !isOfflineMode, !isRefreshingFeeds, ticket == feedRestoreTicket else { return busy }
            let plan = try FeedRecovery(
                listing: listing, workspace: feedWorkspace, ticket: ticket,
                owner: signedReadingOwner, epoch: readingEpoch
            )
            if plan.added > 0 {
                guard updateFeedRows(plan.rows, journal: plan.journal) != nil else {
                    return .notice("Couldn’t save restored sources. Please try again.")
                }
            }
            if plan.skipped > 0 {
                return .notice("Restored \(plan.added). Existing sources with matching addresses were left unchanged.")
            }
            return .restored(plan.added)
        } catch {
            guard authorized() else { return nil }
            return .notice("Couldn’t restore sources. Your current list hasn’t changed. Please try again.")
        }
    }
}
