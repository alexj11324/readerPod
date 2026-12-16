import Foundation
import ReaderPodCore

extension ReaderPodAppStore {
    /// Bind a visible row's operations to the library, edition and grant
    /// actually shown. Artwork updates and playback do not change authority.
    struct QueueSelection {
        let identity: ReadSelection.Edition
        let access: AccessState
        let pinned: Bool
        let favorite: Bool

        init?(_ item: LibraryItemViewModel, epoch: UUID?) {
            guard item.state == .queue, let snapshot = ReadSelection(item, epoch: epoch) else { return nil }
            identity = snapshot.edition
            access = item.accessState
            pinned = item.isPinned
            favorite = item.isFavorite
        }
    }

    enum QueueCommand { case pin, favorite, archive, delete }

    func currentQueueItem(_ selection: QueueSelection?) -> LibraryItemViewModel? {
        guard let selection,
              let epoch = relatedSession?.epoch, epoch == selection.identity.epoch,
              let item = items.first(where: { $0.id == selection.identity.itemID }),
              isVisibleLibraryItem(item),
              let current = QueueSelection(item, epoch: epoch),
              current.identity == selection.identity, current.access == selection.access
        else { return nil }
        return item
    }

    func performQueueCommand(_ command: QueueCommand, on selection: QueueSelection?) {
        guard let selection, let current = currentQueueItem(selection) else { return }
        // If a newer edit already achieved the rendered label's intent, no-op.
        // Never invert the freshly updated value. Existing storage CAS still
        // protects the write from a competing connection.
        switch command {
        case .pin:
            guard current.isPinned == selection.pinned else { return }
            togglePin(current.id)
        case .favorite:
            guard current.isFavorite == selection.favorite else { return }
            toggleFavorite(current.id)
        case .archive: moveItem(current.id, to: .archive)
        case .delete: deleteItem(current.id)
        }
    }
}
