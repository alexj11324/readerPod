import Foundation

/// The catalog containing this journal is local and owner-scoped. A POST
/// acknowledgement, never a domain match, binds a follow to a server UUID.
public struct FeedSyncJournal: Codable, Equatable, Sendable {
    public enum Operation: Equatable, Sendable {
        case follow(localID: String, url: String)
        case unfollow(localID: String, receiptID: String)
    }

    private struct Link: Codable, Equatable, Sendable {
        let submittedURL: String
        var issued = false
        var receiptID: String?
        var deleting = false
    }

    private var links: [String: Link] = [:]
    public init() {}

    public mutating func follow(id: String, url: String) {
        guard !id.isEmpty, !url.isEmpty, links[id] == nil else { return }
        links[id] = Link(submittedURL: url)
    }

    public var acknowledgedIDs: Set<String> { Set(links.values.compactMap(\.receiptID)) }

    /// Bind only receipts returned by this account's subscription list. The
    /// entire batch is already acknowledged; never enqueue it as new follows.
    public mutating func restore(_ rows: [String: FeedSubscriptionDTO]) throws {
        var next = links
        var receipts = acknowledgedIDs
        for (localID, row) in rows {
            guard !localID.isEmpty, next[localID] == nil,
                  let id = UUID(uuidString: row.id), id.uuidString.lowercased() == row.id.lowercased(),
                  id.uuidString != "00000000-0000-0000-0000-000000000000",
                  ShareHandoff.webURL(row.feedURL) != nil,
                  receipts.insert(id.uuidString.lowercased()).inserted else {
                throw LibrarySyncError.staleCommit
            }
            next[localID] = Link(
                submittedURL: row.feedURL, issued: true, receiptID: id.uuidString.lowercased()
            )
        }
        links = next
    }

    public mutating func reconcile(active: Set<String>) {
        let remaining = Set(active.compactMap { links[$0]?.receiptID })
        for (id, link) in links where !active.contains(id) {
            // If an operation was never sent, an unfollow cancels it. When
            // two explicitly followed URLs were acknowledged by the same
            // server subscription, do not remove it while either remains.
            if !link.issued || link.receiptID.map(remaining.contains) == true {
                links[id] = nil
            }
        }
    }

    public func hasUnconfirmedRemoval(active: Set<String>) -> Bool {
        links.contains { !active.contains($0.key) && $0.value.issued && $0.value.receiptID == nil }
    }

    public func next(active: Set<String>) -> Operation? {
        for id in links.keys.sorted() where active.contains(id) {
            if let link = links[id], link.receiptID == nil || link.deleting {
                return .follow(localID: id, url: link.submittedURL)
            }
        }
        for id in links.keys.sorted() where !active.contains(id) {
            if let remote = links[id]?.receiptID,
               !active.contains(where: { links[$0]?.receiptID == remote }) {
                return .unfollow(localID: id, receiptID: remote)
            }
        }
        return nil
    }

    public mutating func markIssued(_ operation: Operation, active: Set<String>) throws {
        guard next(active: active) == operation else { throw LibrarySyncError.staleCommit }
        switch operation {
        case .follow(let id, _):
            links[id]?.issued = true
        case .unfollow(let id, let receipt):
            guard UUID(uuidString: receipt) != nil else { throw LibrarySyncError.staleCommit }
            links[id]?.deleting = true
        }
    }

    public mutating func acknowledge(
        _ operation: Operation, receiptID: String? = nil, active: Set<String>
    ) throws {
        switch operation {
        case .follow(let id, let url):
            guard let raw = receiptID, let server = UUID(uuidString: raw),
                  links[id]?.submittedURL == url, links[id]?.issued == true else {
                throw LibrarySyncError.staleCommit
            }
            links[id]?.receiptID = server.uuidString.lowercased()
            links[id]?.deleting = false
        case .unfollow(let id, let remote):
            guard receiptID == nil, let link = links[id], link.receiptID == remote,
                  link.deleting else { throw LibrarySyncError.staleCommit }
            // An Undo while DELETE was in flight is a fresh explicit follow.
            links[id] = active.contains(id) ? Link(submittedURL: link.submittedURL) : nil
        }
        reconcile(active: active)
    }
}
