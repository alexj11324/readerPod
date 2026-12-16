import Foundation
import ReaderPodCore

extension ArticleReaderView {
    func resolvedBodyCompleteness(for item: LibraryItemViewModel, blocks: [ContentBlock]) -> BodyCompleteness {
        BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: blocks,
            savedVia: item.savedVia.rawValue
        )
    }

    func validatedReadingWork(
        current: LibraryItemViewModel, blocks: [ContentBlock], owner: String, epoch: UUID
    ) -> ForegroundReadingVisit.Work? {
        guard current.readOwnerKey == owner, current.contentVersion > 0,
              !current.isTranscriptItem, !blocks.isEmpty,
              current.accessState == .publicFull || current.accessState == .authorizedFull,
              resolvedBodyCompleteness(for: current, blocks: blocks) == .full else { return nil }
        if current.discoverPreviewURL != nil {
            guard current.confirmsPublishedBody(in: epoch) else { return nil }
        } else {
            guard current.readRevision != nil, UUID(uuidString: current.id) != nil,
                  UUID(uuidString: current.articleID) != nil else { return nil }
        }
        return .init(id: current.id, articleID: current.articleID, owner: owner, epoch: epoch,
                     version: current.contentVersion, revision: current.readRevision,
                     previewURL: current.discoverPreviewURL,
                     publicationEdition: current.publishedReadingProof?.edition)
    }

    // A draft can become a verified save of the same article. Its body
    // authority is per save and owner, not just the public article ID.
    struct HydrationKey: Equatable {
        let saveID: String
        let articleID: String
        let owner: String?
    }

    var hydrationKey: HydrationKey {
        let item = liveItem
        return HydrationKey(saveID: item.id, articleID: item.articleID, owner: item.readOwnerKey)
    }
}
