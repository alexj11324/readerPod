import Foundation
import ReaderPodCore

/// Covers the interval between a signed reading ACK and the next authoritative
/// first Home selection. Does not write history, complete items, hide Related,
/// change explicit unread, or turn the timeline into a second recommendation DB.
struct DiscoverReadWindow {
    private struct Grant: Equatable {
        let owner: String
        let epoch: UUID
        let intent: String
        let save: String?
        let article: String?
        let version: Int?
        let revision: Int?
    }
    private var grants: [String: Grant] = [:]
    private var showsFirst = true
    var snapshot: [String: String] { grants.mapValues(\.intent) }

    mutating func accept(
        _ command: ReadingIntent, owner: String, epoch: UUID, items: [LibraryItemViewModel]
    ) {
        guard command.ownerKey == owner, !command.isAwaitingStatusRefresh else { return }
        let key: String
        if let id = command.itemID {
            guard let row = items.first(where: { $0.id == id }),
                  row.readOwnerKey == owner, row.articleID == command.articleID,
                  row.contentVersion == command.contentVersion, row.accessState == .publicFull,
                  !row.isTranscriptItem, let revision = command.observedRevision,
                  let canonical = DiscoverProjection.storyKey(row.canonicalURL) else { return }
            if command.desiredCompletion != nil {
                // The status reducer has already checked this edition, updated
                // its revision, and installed the authoritative completed flag.
                if row.readRevision == revision + 1, row.readCompleted == command.desiredCompletion {
                    grants[canonical] = nil
                }
                return
            }
            guard row.readRevision == revision else { return }
            key = canonical
        } else {
            guard let url = command.canonicalURL, let canonical = DiscoverProjection.storyKey(url) else { return }
            key = canonical
        }
        guard let seconds = command.duration, (15...86_400).contains(seconds) else { return }
        grants[key] = Grant(owner: owner, epoch: epoch, intent: command.id, save: command.itemID,
                            article: command.articleID, version: command.contentVersion, revision: command.observedRevision)
    }

    mutating func install(first: Bool, verified: Bool, observed: [String: String]) {
        showsFirst = first
        guard first && verified else { return }
        // If an ACK raced this already-projected response, it cannot be
        // reflected by that response. Leave it for the next signed scan.
        for (key, id) in observed where grants[key]?.intent == id { grants[key] = nil }
    }

    func exclusions(for owner: String, epoch: UUID, items: [LibraryItemViewModel]) -> Set<String> {
        guard showsFirst, !grants.isEmpty else { return [] }
        var eligible = Set<String>()
        var veto = Set<String>()
        for row in items where row.readOwnerKey == owner {
            guard let key = DiscoverProjection.storyKey(row.canonicalURL), let grant = grants[key] else { continue }
            if row.readRevision != nil && (row.accessState != .publicFull || row.isTranscriptItem) {
                veto.insert(key)
            }
            if let save = grant.save {
                if row.id == save && row.articleID == grant.article && row.contentVersion == grant.version &&
                    row.readRevision == grant.revision && !row.isTranscriptItem && row.accessState == .publicFull {
                    eligible.insert(key)
                }
            } else if (row.readRevision ?? 0) > 0 && !row.isCompleted {
                // A saved explicit unread beats the old public-preview ACK.
                veto.insert(key)
            }
        }
        return Set(grants.compactMap { key, grant in
            guard grant.owner == owner && grant.epoch == epoch && !veto.contains(key),
                  grant.save == nil || eligible.contains(key) else { return nil }
            return key
        })
    }
}
