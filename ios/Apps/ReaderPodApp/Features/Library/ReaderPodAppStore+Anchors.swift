import Foundation
import ReaderPodCore

extension ReaderPodAppStore {
    var hasPendingLibraryChanges: Bool {
        guard let owner = signedReadingOwner, let libraryStore else { return false }
        return (try? libraryStore.hasPendingLibraryChanges(owner: owner)) ?? true
    }

    /// Route only intentional editor commands through this helper. A projection,
    /// startup restoration or disappearance of an article is not a user delete.
    @discardableResult
    func recordLibraryAnchor(_ value: ReaderAnnotation, replacing old: ReaderAnnotation?, delete: Bool = false) -> Bool {
        guard let item = items.first(where: { $0.id == value.itemID && $0.articleID == value.articleID }) else {
            return apiClient == nil || value.itemID.hasPrefix("preview-")
        }
        // The user may still delete their own prior annotation in Notebook.
        guard delete || supportsPassageAnnotations(item) else { return false }
        guard let owner = item.readOwnerKey, item.readRevision != nil else { return true }
        guard owner == signedReadingOwner, let libraryStore, let epoch = readingEpoch else {
            bannerMessage = "The library changed. Reopen this item before editing."
            return false
        }
        guard UUID(uuidString: value.id) != nil else {
            // Legacy standalone notes have no verified rich highlight parent.
            bannerMessage = "This older note can only be changed on this device."
            return !delete
        }
        let start = value.utf16Start ?? 0, length = value.utf16Length ?? 0
        guard start >= 0, length >= 0, start <= Int.max - length else {
            bannerMessage = "Couldn’t verify this selection."
            return false
        }
        let now = Date()
        var record = HighlightRecord(
            id: value.id, libraryItemID: item.id, articleID: item.articleID, contentVersion: value.contentVersion,
            startLocatorID: value.locatorID, startOffset: start, endOffset: start + length,
            quotedText: value.quotedText, prefixContext: value.prefixContext, suffixContext: value.suffixContext,
            track: value.track, presentationStyle: value.presentationStyle, noteBody: value.noteBody,
            color: value.color, viewLanguage: value.viewLanguage,
            viewMode: value.track == .translation ? .fullTranslation : .original,
            createdAt: value.createdAt, updatedAt: value.updatedAt, deletedAt: delete ? now : nil
        )
        // Canonical HighlightRecord normalizes empty contexts to nil; preserve
        // the editor's exact distinction for the lossless v2 wire.
        record.prefixContext = value.prefixContext
        record.suffixContext = value.suffixContext
        do {
            let draft = try libraryStore.stageLibraryAnchor(
                record, owner: owner, explicitRange: value.utf16Start != nil, inferredTrack: value.isLegacyTrackInferred,
                noteChanged: !delete && (old?.noteBody ?? "") != value.noteBody,
                undoUntil: delete ? now.addingTimeInterval(6) : nil
            )
            if draft.conflict {
                libraryAnchorConflicts = try libraryStore.pendingLibraryAnchors(owner: owner).filter(\.conflict)
                bannerMessage = "This edit is still on this device. Review it in Notebook."
            }
            if delete {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled, let self, self.readingEpoch == epoch else { return }
                    self.queueLibraryDelivery()
                }
            } else { queueLibraryDelivery() }
            return true
        } catch {
            bannerMessage = "Couldn’t save this edit. Try again."
            return false
        }
    }

    func restoreDeletedAnnotation(_ value: ReaderAnnotation) {
        guard !annotations.contains(where: { $0.id == value.id }),
              let item = items.first(where: { $0.id == value.itemID && $0.articleID == value.articleID }) else { return }
        if let owner = item.readOwnerKey, item.readRevision != nil {
            guard owner == signedReadingOwner, let libraryStore else { return }
            do {
                try libraryStore.undoLibraryAnchorDeletion(id: value.id, owner: owner)
                libraryAnchorConflicts = try libraryStore.pendingLibraryAnchors(owner: owner).filter(\.conflict)
            } catch {
                bannerMessage = "This deletion has already been synced. Refresh the library."
                return
            }
        }
        annotations.insert(value, at: 0)
    }

    func resolveLibraryConflict(_ draft: LibraryAnchorDraft, keepCopy: Bool) {
        guard let owner = signedReadingOwner, owner == draft.owner, let libraryStore,
              libraryAnchorConflicts.contains(where: { $0.id == draft.id }) else { return }
        do {
            guard let current = try libraryStore.libraryReplica(owner: owner) else { throw LibrarySyncError.staleCommit }
            try libraryStore.resolveLibraryAnchorConflict(draft, owner: owner, keepingCopy: keepCopy)
            let remaining = try libraryStore.pendingLibraryAnchors(owner: owner)
            annotations = Self.projectLibraryAnnotations(
                local: annotations, items: items, previous: current, new: current, pending: remaining,
                accepted: [draft.record.id.lowercased()]
            )
            libraryAnchorConflicts = remaining.filter(\.conflict)
            queueLibraryDelivery()
        } catch {
            bannerMessage = "The saved item changed. Your local edit is still here."
        }
    }
}
